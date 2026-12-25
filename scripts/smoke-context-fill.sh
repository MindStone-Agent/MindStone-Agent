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
#                   one line naming what was left out; the gateway logs the failed summary and the fallback, and the
#                   next turn opens with the sentence saying what it set aside.
#   c-obey-40000    auto_compact, routing.pi.compaction.reserveTokens 40,000, on a 131,072-token model, with a model that
#   c-obey-16384    keeps all of the previous summary and adds to it each time; then reserve 16,384 with no floor (the
#                   settings Pi had on 0.3.1-beta). The model obeys the gateway's condense ask. Turns answer past the
#                   point where the summary outgrew its budget; every compaction is the model's; the history shrinks
#                   after each ask, and the ask is logged.
#   c-ignore-short  As c-obey-16384, but the model ignores the condense ask: a summary within its budget is kept even
#                   when its history didn't shrink, every compaction stays the model's, and the log says it didn't shrink.
#   c-ignore-over   reserve 16,384, a model that also writes past its budget (as a provider that ignores max_tokens
#                   does): the check fails an over-budget summary, with no condense ask involved.
#   c-lopsided      reserve 16,384, a split turn's two summaries: a history near its budget in prose and a turn prefix
#                   in dense text. Each is measured by its own call, so the pair passes; one ratio for both would have
#                   put the history over its budget.
#   d-request       sliding_window on a 32,768-token model, summaries failing, a turn whose request alone is over the
#                   window: that turn is answered with a note naming its size and what to do, the request reaches the
#                   model whole (never cut), nothing loops, the gateway logs it, and the next turn answers its own.
#                   With summaries failing, nothing is compacted for it: the history stays as it was, and the request
#                   alone is left out of what the next turn sends.
#   d-request-summarized  The same with summaries working.
#   too-large       A 16,384-token model, a turn, then a 100,000-character paste refused with Ollama's 400 whose summary
#                   is refused the same way: that turn gets the too-long note exactly, no compaction is written, the next
#                   turn answers its own with the first turn still sent, and no set-aside sentence (nothing was left out).
#   too-large-restart  The same, with the gateway stopped and started again after turns 2 and 3 (the session is read back
#                   from its file): turns 3 and 4 answer their own, the message is never sent again, and every snapshot of
#                   the session file (after each turn and at each restart) starts with the bytes of the one before.
#   too-large-midrun  A 32,768-token model whose provider counts a 90,000-character paste under the gateway's characters / 4
#                   (the stub's window is 65,536), summaries failing, and a turn of that paste with one read: Pi's threshold
#                   check between the calls (auto_compact) never leaves the request out, so that turn gets the too-long note
#                   exactly and the next answers its own (in both modes).
#   too-large-answered  The same window and provider, summaries failing, a turn, a 90,000-character paste the provider takes
#                   and answers (it writes past the 1-token budget), then two turns: the paste's turn keeps its answer;
#                   Pi's check before the next prompt sets both earlier turns aside (not even the newest fits, so nothing
#                   is kept, never that answer without its question), and the next turn's sentence never says the
#                   answered message wasn't answered (in both modes).
#   d-band-sliding  A 32,768-token model, a paste that fits Pi's keep-recent room by characters / 4 but not the
#   d-band-auto     provider's count (the window bounds that room, so Pi has a cut): every turn answers its own request
#                   or the note naming its size, never at the window with nothing written; the next turn answers its own.
#   loop-sliding    The same window, a turn of 40 small tool reads in one loop: it answers its own request.
#   loop-auto
#   f-mute          A turn the provider always stops at the window with 1 token (Pi prepares no compaction there): the
#                   turn is answered with a note naming its size and what to do, and the gateway logs it.
#   e-secret        Summaries failing with a provider error that echoes the request and carries a marker: the marker is
#                   never in the gateway log or the session, and the log names only the status, the code and the length.
#   reason-short-sliding  A 262,144-token model whose second turn's calls stop at "length" having spent their whole
#   reason-short-auto     budget on reasoning (shown as reasoning text), in a short chat with room to spare (#750): that
#                   turn is answered "the model returned no text (stop reason: length)", with no window-full note, no
#                   compaction and no too-long note, and the turns around it answer their own.
#   reason-long-sliding  The same in a longer chat (a first turn of ten reads, over half the room) with the reasoning
#   reason-long-auto     hidden (only its count, as OpenAI's API gives it): nothing is set aside, so the next turn is
#                   still sent the first.
#   full-reasoning-full-sliding  A control beside the full-<form> table: a reasoning model that spends whatever budget
#   full-reasoning-full-auto     the full window left it (more than 1 token, all reasoning) is still window-full, with the
#                   one-token rows' outcome. Pi cuts that call's budget (to about 1,300, below the session's 4,096 or
#                   32,768), so these rows are full by the cut (#755) as well as by the line, and don't show the line
#                   on its own.
#   full-reasoning-line-sliding  The line on its own: a 16,384-token model whose maxTokens is 512, summaries failing,
#   full-reasoning-line-auto     and a second turn with a 1,000-character CJK paste (the stub counts each character as
#                   a token, Pi a quarter of one) whose call spends that whole budget on reasoning. Pi doesn't cut the
#                   budget (its estimate leaves more than 512), and the request with the reply reaches the window less
#                   4,096 but not the window, by the provider's count: only the line with Pi's 4,096 makes the turn
#                   window-full. The note says to send it again, and the next turn's sentence names both turns.
#   reason-cut-auto  auto_compact, a 65,536-token model, summaries failing, and a second turn whose request carries a
#                   140,000-character paste the provider counts at about characters / 5 (Pi estimates characters / 4):
#                   Pi cuts that turn's reply budget below 32,768 on its call and its retry, the model spends each on
#                   reasoning, and the request with the reply stays under the window less 4,096 by the provider's count.
#                   That turn is window-full (#755): the note, the gateway's compaction after it, and the next turn's
#                   sentence, never "the model returned no text". No sliding_window row reaches this: there the
#                   gateway's own window keeps the request, the session's budget (at most a quarter of the window) and
#                   Pi's 4,096 under 92% of the model's window, so Pi cuts the budget only when its estimate runs over
#                   the gateway's by more than the 8% left; the unit rows cover the rule in that mode.
#   reason-short-w64-sliding  sliding_window, a 65,536-token model (its session's budget is 16,384, a quarter of the
#                   window, below the catalog's 32,768), a second turn that spends that whole budget on reasoning in a
#                   short chat: Pi didn't cut it, so the turn is answered "the model returned no text (stop reason:
#                   length)", with no note and no compaction.
#   unit            The compaction handler called directly: a split turn with nothing earlier to summarize, a summary
#                   whose usage is mostly reasoning, the ratio held at both ends of its range, a turn stopped between a
#                   call and its result, an answered turn too big for the room (nothing kept, never its answer without
#                   its question), the fallback's room bounded by the window, and the keep-recent room bounded
#                   by the window as Pi reads its settings (plain and per model).
# Every turn must answer its own request (its own TURN marker): a fallback never leaves the turn's request out. Every
# fallback compaction is checked to leave out each tool call with all its results, in the entry and in what is kept.
# Each check prints "ok <name>" or "FAIL <name>" (scripts/smoke-context-fill-mutation.sh reads them). Binds ports
# base+170 to base+309 (a gateway and its stub per conversation). Synthetic keys and data only, no live model.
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

# A plan line is "<calls> <file,file,...>" (a turn: that many reads of those files, cycling), "paste <characters>" (a
# turn whose request carries a paste that long and reads nothing), "pc<characters> <file>" (a paste that long and one
# read of that file), "control <word>" (the stub's summary mode from then on) or "restart -" (the gateway is stopped
# and started again between turns). STUB_REAL_WINDOW: the stub's own window when it isn't the model's. FILL_PASTE=words:
# a paste is four-letter words, each with one space, which the stub counts as about characters / 5, below Pi's
# characters / 4 (the default paste's prose counts above it). FILL_PASTE=cjk: CJK characters, one token each to the
# stub, a quarter of one to Pi. FILL_MAX_TOKENS: the model's maxTokens (32,768 when unset).
files_of() { local prefix="$1" from="$2" to="$3" ext="${4:-txt}" out="" i; for i in $(seq "${from}" "${to}"); do out="${out},${prefix}-${i}.${ext}"; done; printf '%s' "${out#,}"; }

# fill_conversation <name> <port offset> <mode> <window> <routing.pi.compaction as JSON> <plan file>; the stub's
# settings come from the STUB_* variables the caller sets.
fill_conversation() {
  local name="$1" offset="$2" mode="$3" window="$4" compaction="$5" plan="$6"
  local dir="${TEMP_RUNTIME}/${name}" gateway_port=$((SMOKE_PORT_BASE + offset)) stub_port=$((SMOKE_PORT_BASE + offset + 1))
  mkdir -p "${dir}"
  : >"${dir}/pids"; : >"${dir}/replies.tsv"; : >"${dir}/requests.jsonl"; : >"${dir}/curl.tsv"
  MINDSTONE_AGENT_RUNTIME_DIR="${dir}" ./scripts/init-runtime.sh >"${dir}/init.log" 2>&1
  STUB_PORT="${stub_port}" STUB_WINDOW="${STUB_REAL_WINDOW:-${window}}" STUB_RECORD="${dir}/requests.jsonl" STUB_CONTROL="${dir}/control" \
    node "${SCRIPT_DIR}/stub-context-fill.mjs" >"${dir}/stub.json" 2>"${dir}/stub.err" &
  echo "$!" >>"${dir}/pids"
  local waited=0
  until [[ -s "${dir}/stub.json" ]]; do sleep 0.1; waited=$((waited + 1)); (( waited < 100 )) || { echo "${name}: the stub didn't start"; cat "${dir}/stub.err"; return 1; }; done
  MINDSTONE_AGENT_RUNTIME_DIR="${dir}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" FILL_URL="http://127.0.0.1:${stub_port}/v1" FILL_WINDOW="${window}" npx tsx -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
const result = upsertIsolatedProvider(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`, "fill", { name: "fill", baseUrl: process.env.FILL_URL, api: "openai-completions", apiKey: "fill-synthetic-key", models: [{ id: "fill-model", contextWindow: Number(process.env.FILL_WINDOW), maxTokens: Number(process.env.FILL_MAX_TOKENS ?? 32768), input: ["text", "image"] }] as never });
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
  local n=0 calls files body rc
  while read -r calls files; do
    [[ -n "${calls}" ]] || continue
    if [[ "${calls}" == "control" ]]; then printf '%s\n' "${files}" >"${dir}/control"; continue; fi
    # The gateway is stopped (its process gone) and started again: the session is read back from its file. The pids
    # file lists the stub first, then the live gateway, so its last line is the live gateway. The session's files are kept
    # as they are at the restart (restart-<turn>), for the append-only check.
    if [[ "${calls}" == "restart" ]]; then
      local gw; gw="$(tail -1 "${dir}/pids")"; kill "${gw}" >/dev/null 2>&1 || true
      waited=0; while kill -0 "${gw}" 2>/dev/null; do sleep 0.2; waited=$((waited + 1)); (( waited < 100 )) || { echo "${name}: the gateway didn't stop"; return 1; }; done
      # Its pid is gone from the list, so the cleanup never signals a process that later took that number.
      grep -vx "${gw}" "${dir}/pids" >"${dir}/pids.next" || true; mv "${dir}/pids.next" "${dir}/pids"
      cp -R "${dir}/pi-sessions" "${dir}/restart-${n}" 2>/dev/null || true
      env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${dir}" MINDSTONE_AGENT_GATEWAY_PORT="${gateway_port}" MS_FILL_TOKEN="context-fill-smoke-token" \
        ./scripts/start-gateway.sh >>"${dir}/gateway.log" 2>&1 &
      echo "$!" >>"${dir}/pids"
      waited=0; until curl -sf "http://127.0.0.1:${gateway_port}/health" >/dev/null 2>&1; do sleep 0.5; waited=$((waited + 1)); (( waited < 120 )) || { echo "${name}: the gateway didn't start again"; tail -20 "${dir}/gateway.log"; return 1; }; done
      continue
    fi
    n=$((n + 1))
    # The body goes to curl from a file, never as an argument: a turn's body can be far over the 128 KiB Linux allows
    # one argument (d-request's is about 260,000 characters).
    body="${dir}/body-${n}.json"
    SENT="${dir}/sent-${n}.txt" BODY="${body}" MARK="$(printf 'TURN-%02d' "${n}")" CALLS="${calls}" FILES="${files}" node -e '
const line = process.env.FILL_PASTE === "words" ? "word " : process.env.FILL_PASTE === "cjk" ? "系统记录了异常登录来源地址不在允许列表中" : "the service restarted after the health check failed on node seven, then recovered ";
const pc = /^pc(\d+)$/.exec(process.env.CALLS);
const length = pc ? Number(pc[1]) : Number(process.env.FILES);
const paste = process.env.CALLS === "paste" || pc ? " Here is the log: " + line.repeat(Math.ceil(length / line.length) + 1).slice(0, length) : "";
const calls = process.env.CALLS === "paste" ? "0" : pc ? "1" : process.env.CALLS, files = process.env.CALLS === "paste" ? "none" : process.env.FILES;
const text = `${process.env.MARK} FILL calls=${calls} files=${files} Please read these files and report.${paste}`;
require("fs").writeFileSync(process.env.SENT, text);
require("fs").writeFileSync(process.env.BODY, JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }))'
    echo "{\"turnStart\":${n}}" >>"${dir}/requests.jsonl"
    # curl's exit code is kept for the check that every request was sent: a curl that couldn't start or send (or timed
    # out) is a named failure, never read as the product's answer.
    rc=0
    curl -sS -m 600 -X POST -H "Authorization: Bearer context-fill-smoke-token" -H 'content-type: application/json' \
      -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: fill-owner" -H "x-mindstone-conversation-id: conv-${name}" \
      --data-binary "@${body}" "http://127.0.0.1:${gateway_port}/v1/chat/completions" >"${dir}/reply.json" || rc=$?
    printf '%s\t%s\n' "${n}" "${rc}" >>"${dir}/curl.tsv"
    printf '%s\t%s\n' "${n}" "$(node -e 'const s=require("fs").readFileSync(process.argv[1],"utf8");try{const b=JSON.parse(s);process.stdout.write(String(b.choices?.[0]?.message?.content ?? JSON.stringify(b)).replace(/\s+/g," ").slice(0,900))}catch{process.stdout.write(s.replace(/\s+/g," ").slice(0,900))}' "${dir}/reply.json")" >>"${dir}/replies.tsv"
    # FILL_SNAPSHOTS=1: the session's files after each turn, so the checker can show a turn only appended to them.
    if [[ "${FILL_SNAPSHOTS:-}" == "1" ]]; then cp -R "${dir}/pi-sessions" "${dir}/after-${n}" 2>/dev/null || true; fi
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

# c-ignore-short: ten turns, so the ignored asks stay within the summary's budget.
head -10 "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/plan-c-ten.txt"
printf '0 none\npaste 74000\n0 none\n' >"${TEMP_RUNTIME}/plan-band.txt"
{ echo "40 $(files_of small 1 40)"; echo "0 none"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-loop.txt"
printf '0 none\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-mute.txt"
{ echo "10 $(files_of small 1 10)"; echo "10 $(files_of small 11 20)"; echo "10 $(files_of small 21 30)"; echo "0 none"; echo "paste 40000"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-secret.txt"
# A 16,384-token model (the agent's instructions and tools alone are about 11,000 of the provider's tokens): a 12,000-
# character paste, a 20,000-character one at reserve 4,096, and a turn of 20 reads, each followed by two turns.
printf '0 none\npaste 12000\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-w16-paste.txt"
printf '0 none\npaste 20000\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-w16-reserve.txt"
{ echo "20 $(files_of small 1 20)"; echo "0 none"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-w16-loop.txt"
printf '0 none\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-w8.txt"
# full-<form>: every window-full form a provider gives (stub-context-fill.mjs, STUB_FULL_FORM), when a turn's request
# passes 40,000 characters as the stub counts them (the agent's instructions and tools are about 35,000): a turn, a
# turn with a 9,000-character paste (the full turn), then two turns. Summaries fail, so Pi's one recovery attempt
# can't summarize the paste away and the turn ends in that form.
printf '0 none\npaste 9000\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-full.txt"
# full-reasoning-line-*: the same with a 1,000-character paste (CJK, FILL_PASTE=cjk) on its second turn.
printf '0 none\npaste 1000\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-full-line.txt"
# o36, o44: a llama.cpp-style server refusing every request over 36,000 or 44,000 characters (summaries too).
{ echo "6 $(files_of small 1 6)"; echo "0 none"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-o36.txt"
{ echo "8 $(files_of small 1 8)"; echo "0 none"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-o44.txt"
# r16-many: four reads a turn for eight turns, then two turns, on a 16,384-token model.
: >"${TEMP_RUNTIME}/plan-r16-many.txt"; for t in 1 2 3 4 5 6 7 8; do echo "4 $(files_of small $(( t * 4 - 3 )) $(( t * 4 )))" >>"${TEMP_RUNTIME}/plan-r16-many.txt"; done; printf '0 none\n0 none\n' >>"${TEMP_RUNTIME}/plan-r16-many.txt"
# nat-silent: a turn of 20 reads, summaries working, a provider that overflows silently (by its own count).
{ echo "20 $(files_of small 1 20)"; echo "0 none"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-nat-silent.txt"
# set-aside: two answered turns, then a 29,500-character paste whose turn the stub stops at the window (STUB_MUTE_MARKER;
# no natural shape reaches this: with summaries working Pi's own recovery summarizes the request first, and a natural
# full window there needs a request too big on its own). Reserve 4,096 keeps Pi from compacting at this size (the
# session holds only the gateway's compaction), so the earlier turns are still in view; the gateway's room (about 8,700
# to 8,800, with the folder path's length) is smaller than the newest turn, so it sets aside the request with them, and
# the note says to send it again.
printf '0 none\n0 none\npaste 29500\n0 none\n' >"${TEMP_RUNTIME}/plan-set-aside.txt"
# too-large: a turn, a 100,000-character paste (about 25,000 tokens by characters / 4 on a 16,384-token window), a turn.
printf '0 none\npaste 100000\n0 none\n' >"${TEMP_RUNTIME}/plan-too-large.txt"
# too-large-restart: the same, with the gateway restarted after turns 2 and 3, then a fourth turn.
printf '0 none\npaste 100000\nrestart -\n0 none\nrestart -\n0 none\n' >"${TEMP_RUNTIME}/plan-too-large-restart.txt"
# too-large-midrun: a turn, a 90,000-character paste with one read (about 22,500 tokens by characters / 4, near the
# 32,768 window with the instructions and tools), a turn.
printf '0 none\npc90000 small-1.txt\n0 none\n' >"${TEMP_RUNTIME}/plan-too-large-midrun.txt"
# too-large-answered: a turn, a 90,000-character paste the provider takes and answers (it writes past the 1-token budget),
# then two turns.
printf '0 none\npaste 90000\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-too-large-answered.txt"
# cert: four reads, then three turns; the 1-token answer at a full window is "Certainly".
{ echo "4 $(files_of small 1 4)"; echo "0 none"; echo "0 none"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-cert.txt"
printf '0 none\n0 none\n0 none\n' >"${TEMP_RUNTIME}/plan-cut.txt"
# reason-long: a turn of ten reads (about 160,000 of the provider's tokens), then two turns.
{ echo "10 $(files_of mix 1 10)"; echo "0 none"; echo "0 none"; } >"${TEMP_RUNTIME}/plan-reason-long.txt"
# reason-cut-auto: a turn, a turn with a 140,000-character paste of four-letter words (FILL_PASTE=words), then a turn.
printf '0 none\npaste 140000\n0 none\n' >"${TEMP_RUNTIME}/plan-reason-cut.txt"

STUB_SUMMARY=short fill_conversation a 170 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-a.txt" >"${TEMP_RUNTIME}/a.log" 2>&1 &
STUB_SUMMARY=short fill_conversation b 172 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-b.txt" >"${TEMP_RUNTIME}/b.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=obey STUB_SUMMARY_ADD=5000 fill_conversation c-obey-40000 174 auto_compact 131072 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/c-obey-40000.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=obey STUB_SUMMARY_ADD=2500 fill_conversation c-obey-16384 176 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/c-obey-16384.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=ignore STUB_SUMMARY_ADD=2500 fill_conversation c-ignore-short 178 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c-ten.txt" >"${TEMP_RUNTIME}/c-ignore-short.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=ignore STUB_IGNORE_MAX=1 STUB_SUMMARY_FIRST=2000 STUB_SUMMARY_ADD=12000 fill_conversation c-ignore-over 180 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/c-ignore-over.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=obey STUB_SUMMARY_FIRST=12400 STUB_SUMMARY_ADD=500 STUB_PREFIX_CJK=3000 fill_conversation c-lopsided 182 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c-short.txt" >"${TEMP_RUNTIME}/c-lopsided.log" 2>&1 &
STUB_SUMMARY=fail fill_conversation d-request 184 sliding_window 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-d.txt" >"${TEMP_RUNTIME}/d-request.log" 2>&1 &
STUB_SUMMARY=short fill_conversation d-request-summarized 186 sliding_window 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-d.txt" >"${TEMP_RUNTIME}/d-request-summarized.log" 2>&1 &
STUB_SUMMARY=short fill_conversation d-band-sliding 188 sliding_window 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-band.txt" >"${TEMP_RUNTIME}/d-band-sliding.log" 2>&1 &
STUB_SUMMARY=short fill_conversation d-band-auto 190 auto_compact 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-band.txt" >"${TEMP_RUNTIME}/d-band-auto.log" 2>&1 &
STUB_SUMMARY=short fill_conversation loop-sliding 192 sliding_window 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-loop.txt" >"${TEMP_RUNTIME}/loop-sliding.log" 2>&1 &
STUB_SUMMARY=short fill_conversation loop-auto 194 auto_compact 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-loop.txt" >"${TEMP_RUNTIME}/loop-auto.log" 2>&1 &
STUB_SUMMARY=short STUB_MUTE_MARKER=TURN-02 fill_conversation f-mute 196 sliding_window 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-mute.txt" >"${TEMP_RUNTIME}/f-mute.log" 2>&1 &
STUB_SUMMARY=error-echo STUB_MUTE_MARKER=TURN-05 fill_conversation e-secret 198 auto_compact 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-secret.txt" >"${TEMP_RUNTIME}/e-secret.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation w16-paste-sliding 200 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-w16-paste.txt" >"${TEMP_RUNTIME}/w16-paste-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation w16-paste-auto 202 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-w16-paste.txt" >"${TEMP_RUNTIME}/w16-paste-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation w16-reserve-sliding 204 sliding_window 16384 '{"reserveTokens":4096,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-w16-reserve.txt" >"${TEMP_RUNTIME}/w16-reserve-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation w16-reserve-auto 206 auto_compact 16384 '{"reserveTokens":4096,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-w16-reserve.txt" >"${TEMP_RUNTIME}/w16-reserve-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation w16-loop-sliding 208 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-w16-loop.txt" >"${TEMP_RUNTIME}/w16-loop-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation w16-loop-auto 210 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-w16-loop.txt" >"${TEMP_RUNTIME}/w16-loop-auto.log" 2>&1 &
STUB_SUMMARY=short fill_conversation w8-sliding 212 sliding_window 8192 '{}' "${TEMP_RUNTIME}/plan-w8.txt" >"${TEMP_RUNTIME}/w8-sliding.log" 2>&1 &
STUB_SUMMARY=short fill_conversation w8-auto 214 auto_compact 8192 '{}' "${TEMP_RUNTIME}/plan-w8.txt" >"${TEMP_RUNTIME}/w8-auto.log" 2>&1 &
offset=222
for form in empty one-token one-nousage llama400 ollama400 silent; do
  for mode in sliding auto; do
    full_mode=sliding_window; [[ "${mode}" == "auto" ]] && full_mode=auto_compact
    plan="${TEMP_RUNTIME}/plan-full.txt"
    FILL_SNAPSHOTS=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM="${form}" STUB_SUMMARY=fail fill_conversation "full-${form}-${mode}" "${offset}" "${full_mode}" 16384 '{}' "${plan}" >"${TEMP_RUNTIME}/full-${form}-${mode}.log" 2>&1 &
    offset=$((offset + 2))
  done
done
# full-nousage-all: a provider that never reports usage: the gateway sizes from characters / 4 with the overhead.
FILL_SNAPSHOTS=1 STUB_NO_USAGE=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=one-nousage STUB_SUMMARY=fail fill_conversation full-nousage-all-sliding 216 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-full.txt" >"${TEMP_RUNTIME}/full-nousage-all-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_NO_USAGE=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=one-nousage STUB_SUMMARY=fail fill_conversation full-nousage-all-auto 218 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-full.txt" >"${TEMP_RUNTIME}/full-nousage-all-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_400_CHARS=36000 STUB_IGNORE_MAX=1 STUB_SUMMARY=short fill_conversation o36-sliding 246 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-o36.txt" >"${TEMP_RUNTIME}/o36-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_400_CHARS=36000 STUB_IGNORE_MAX=1 STUB_SUMMARY=short fill_conversation o36-auto 248 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-o36.txt" >"${TEMP_RUNTIME}/o36-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_400_CHARS=44000 STUB_IGNORE_MAX=1 STUB_SUMMARY=short fill_conversation o44-sliding 250 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-o44.txt" >"${TEMP_RUNTIME}/o44-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_400_CHARS=44000 STUB_IGNORE_MAX=1 STUB_SUMMARY=short fill_conversation o44-auto 252 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-o44.txt" >"${TEMP_RUNTIME}/o44-auto.log" 2>&1 &
STUB_SUMMARY=short fill_conversation w4-sliding 254 sliding_window 4096 '{}' "${TEMP_RUNTIME}/plan-w8.txt" >"${TEMP_RUNTIME}/w4-sliding.log" 2>&1 &
STUB_SUMMARY=short fill_conversation w4-auto 256 auto_compact 4096 '{}' "${TEMP_RUNTIME}/plan-w8.txt" >"${TEMP_RUNTIME}/w4-auto.log" 2>&1 &
STUB_CUT_MARKER=TURN-02 STUB_SUMMARY=short fill_conversation cut-usage 258 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-cut.txt" >"${TEMP_RUNTIME}/cut-usage.log" 2>&1 &
STUB_ERROR_MARKER=TURN-02 STUB_SUMMARY=short fill_conversation route-secret 260 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-cut.txt" >"${TEMP_RUNTIME}/route-secret.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation r16-many-sliding 262 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-r16-many.txt" >"${TEMP_RUNTIME}/r16-many-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SUMMARY=short fill_conversation r16-many-auto 264 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-r16-many.txt" >"${TEMP_RUNTIME}/r16-many-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SILENT=1 STUB_SUMMARY=short fill_conversation nat-silent-sliding 266 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-nat-silent.txt" >"${TEMP_RUNTIME}/nat-silent-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_SILENT=1 STUB_SUMMARY=short fill_conversation nat-silent-auto 268 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-nat-silent.txt" >"${TEMP_RUNTIME}/nat-silent-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_MUTE_MARKER=TURN-03 STUB_SUMMARY=fail fill_conversation set-aside-sliding 272 sliding_window 32768 '{"reserveTokens":4096,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-set-aside.txt" >"${TEMP_RUNTIME}/set-aside-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_ONE_TOKEN=Certainly STUB_SUMMARY=short fill_conversation cert-sliding 270 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-cert.txt" >"${TEMP_RUNTIME}/cert-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=ollama400 STUB_SUMMARY=ollama400 fill_conversation too-large-sliding 274 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-too-large.txt" >"${TEMP_RUNTIME}/too-large-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=ollama400 STUB_SUMMARY=ollama400 fill_conversation too-large-auto 276 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-too-large.txt" >"${TEMP_RUNTIME}/too-large-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=ollama400 STUB_SUMMARY=ollama400 fill_conversation too-large-restart-sliding 278 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-too-large-restart.txt" >"${TEMP_RUNTIME}/too-large-restart-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=ollama400 STUB_SUMMARY=ollama400 fill_conversation too-large-restart-auto 280 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-too-large-restart.txt" >"${TEMP_RUNTIME}/too-large-restart-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_REAL_WINDOW=65536 STUB_SUMMARY=fail fill_conversation too-large-midrun-auto 282 auto_compact 32768 '{}' "${TEMP_RUNTIME}/plan-too-large-midrun.txt" >"${TEMP_RUNTIME}/too-large-midrun-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_REAL_WINDOW=65536 STUB_SUMMARY=fail fill_conversation too-large-midrun-sliding 284 sliding_window 32768 '{}' "${TEMP_RUNTIME}/plan-too-large-midrun.txt" >"${TEMP_RUNTIME}/too-large-midrun-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_IGNORE_MAX=1 STUB_REAL_WINDOW=65536 STUB_SUMMARY=fail fill_conversation too-large-answered-auto 286 auto_compact 32768 '{}' "${TEMP_RUNTIME}/plan-too-large-answered.txt" >"${TEMP_RUNTIME}/too-large-answered-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_IGNORE_MAX=1 STUB_REAL_WINDOW=65536 STUB_SUMMARY=fail fill_conversation too-large-answered-sliding 288 sliding_window 32768 '{}' "${TEMP_RUNTIME}/plan-too-large-answered.txt" >"${TEMP_RUNTIME}/too-large-answered-sliding.log" 2>&1 &
# reason-*: a reasoning model whose second turn spends its whole budget on reasoning, with room in the window (#750);
# full-reasoning-full-*: the same model at a full window (beside the full-<form> loop, whose offsets end at 245).
STUB_REASON_MARKER=TURN-02 STUB_SUMMARY=short fill_conversation reason-short-sliding 290 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-cut.txt" >"${TEMP_RUNTIME}/reason-short-sliding.log" 2>&1 &
STUB_REASON_MARKER=TURN-02 STUB_SUMMARY=short fill_conversation reason-short-auto 292 auto_compact 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-cut.txt" >"${TEMP_RUNTIME}/reason-short-auto.log" 2>&1 &
STUB_REASON_MARKER=TURN-02 STUB_REASON_HIDDEN=1 STUB_SUMMARY=short fill_conversation reason-long-sliding 294 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-reason-long.txt" >"${TEMP_RUNTIME}/reason-long-sliding.log" 2>&1 &
STUB_REASON_MARKER=TURN-02 STUB_REASON_HIDDEN=1 STUB_SUMMARY=short fill_conversation reason-long-auto 296 auto_compact 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-reason-long.txt" >"${TEMP_RUNTIME}/reason-long-auto.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=reasoning-full STUB_SUMMARY=fail fill_conversation full-reasoning-full-sliding 298 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-full.txt" >"${TEMP_RUNTIME}/full-reasoning-full-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 STUB_FULL_ABOVE=40000 STUB_FULL_FORM=reasoning-full STUB_SUMMARY=fail fill_conversation full-reasoning-full-auto 300 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-full.txt" >"${TEMP_RUNTIME}/full-reasoning-full-auto.log" 2>&1 &
STUB_NO_USAGE=1 STUB_CUT_MARKER=TURN-02 STUB_SUMMARY=short fill_conversation cut-nousage 220 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-cut.txt" >"${TEMP_RUNTIME}/cut-nousage.log" 2>&1 &
# reason-cut-auto: a reasoning stop that spent a budget Pi cut, below the line by the provider's count (#755);
# reason-short-w64-sliding: a reasoning stop at a budget Pi didn't cut, on a model whose session maxTokens (a quarter of
# the 65,536 window, 16,384) is below its catalog's (32,768).
FILL_SNAPSHOTS=1 FILL_PASTE=words STUB_REASON_MARKER=TURN-02 STUB_SUMMARY=fail fill_conversation reason-cut-auto 302 auto_compact 65536 '{}' "${TEMP_RUNTIME}/plan-reason-cut.txt" >"${TEMP_RUNTIME}/reason-cut-auto.log" 2>&1 &
STUB_REASON_MARKER=TURN-02 STUB_SUMMARY=short fill_conversation reason-short-w64-sliding 304 sliding_window 65536 '{}' "${TEMP_RUNTIME}/plan-cut.txt" >"${TEMP_RUNTIME}/reason-short-w64-sliding.log" 2>&1 &
# full-reasoning-line-*: a reasoning stop at a budget Pi didn't cut (maxTokens 512) that only the line with Pi's 4,096
# makes window-full.
FILL_SNAPSHOTS=1 FILL_MAX_TOKENS=512 FILL_PASTE=cjk STUB_REASON_MARKER=TURN-02 STUB_SUMMARY=fail fill_conversation full-reasoning-line-sliding 306 sliding_window 16384 '{}' "${TEMP_RUNTIME}/plan-full-line.txt" >"${TEMP_RUNTIME}/full-reasoning-line-sliding.log" 2>&1 &
FILL_SNAPSHOTS=1 FILL_MAX_TOKENS=512 FILL_PASTE=cjk STUB_REASON_MARKER=TURN-02 STUB_SUMMARY=fail fill_conversation full-reasoning-line-auto 308 auto_compact 16384 '{}' "${TEMP_RUNTIME}/plan-full-line.txt" >"${TEMP_RUNTIME}/full-reasoning-line-auto.log" 2>&1 &
wait
for name in a b c-obey-40000 c-obey-16384 c-ignore-short c-ignore-over c-lopsided d-request d-request-summarized d-band-sliding d-band-auto loop-sliding loop-auto f-mute e-secret w16-paste-sliding w16-paste-auto w16-reserve-sliding w16-reserve-auto w16-loop-sliding w16-loop-auto w8-sliding w8-auto cut-nousage full-nousage-all-sliding full-nousage-all-auto $(for f in empty one-token one-nousage llama400 ollama400 silent; do printf 'full-%s-sliding full-%s-auto ' "$f" "$f"; done) o36-sliding o36-auto o44-sliding o44-auto w4-sliding w4-auto cut-usage route-secret r16-many-sliding r16-many-auto nat-silent-sliding nat-silent-auto cert-sliding set-aside-sliding too-large-sliding too-large-auto too-large-restart-sliding too-large-restart-auto too-large-midrun-auto too-large-midrun-sliding too-large-answered-auto too-large-answered-sliding reason-short-sliding reason-short-auto reason-long-sliding reason-long-auto full-reasoning-full-sliding full-reasoning-full-auto reason-cut-auto reason-short-w64-sliding full-reasoning-line-sliding full-reasoning-line-auto; do tail -1 "${TEMP_RUNTIME}/${name}.log"; done

# unit: the compaction handler called directly on crafted sessions (the built gateway, no model).
node --input-type=module - "${PROJECT_ROOT}" >"${TEMP_RUNTIME}/unit.txt" 2>&1 <<'UNIT' || true
const root = process.argv[2];
const ext = await import(`${root}/packages/mindstone-gateway/dist/pi-context-pruning-extension.js`);
const exec = await import(`${root}/packages/mindstone-gateway/dist/pi-session-executor.js`);
const check = (name, ok, detail) => console.log(ok ? `ok unit: ${name}` : `FAIL unit: ${name}: ${detail}`);
const MARK = ext.SPLIT_TURN_MARKER;
let n = 0;
// reason and willRetry as Pi sends them (agent-session.ts): willRetry is true only on overflow recovery of a refused attempt.
async function run({ branch, preparation, runtime, live = true, model = { contextWindow: 131072, maxTokens: 32768 }, system = "sys", tools = [], reason = "threshold", willRetry = false }) {
  const id = `unit-${++n}`;
  const unbind = ext.bindMindStoneCompactionRuntime(id, { turnInProgress: () => live, omit() {}, ...runtime });
  let handler;
  ext.createMindStoneCompactionExtension()({ on: (name, fn) => { if (name === "session_before_compact") handler = fn; }, getAllTools: () => tools, getActiveTools: () => tools.map((t) => t.name) });
  try {
    return await handler({ type: "session_before_compact", preparation, branchEntries: branch, reason, willRetry }, { model, sessionManager: { getSessionId: () => id }, getSystemPrompt: () => system });
  } finally { unbind(); }
}
const msg = (id, role, content, extra = {}) => ({ id, type: "message", message: { role, content, ...extra } });
const call = (id, callId, size = 10) => msg(id, "assistant", [{ type: "toolCall", id: callId, name: "read", arguments: { path: "x".repeat(size) } }]);
const result = (id, callId, size) => msg(id, "toolResult", [{ type: "text", text: "r".repeat(size) }], { toolCallId: callId });

// A split turn with nothing earlier to summarize: Pi makes no history call, so no condense ask and no history check.
{
  const history = "## Goal\nThe QA run." + " the qa run checked the endpoint and noted the follow-up".repeat(600);
  const previous = `${history}${MARK}## Original Request\nTURN-05 prefix one`;
  const branch = [msg("u1", "user", "TURN-05 FILL"), call("a1", "c1"), result("r1", "c1", 4000),
    { id: "k1", type: "compaction", summary: previous, fromHook: true, usage: { output: Math.ceil(history.length / 4) }, details: { readFiles: [], modifiedFiles: [], mindstone: { path: "model", historyTokens: Math.ceil(history.length / 4) } } },
    call("a2", "c2"), result("r2", "c2", 4000), call("a3", "c3"), result("r3", "c3", 4000)];
  let asked;
  const out = await run({ branch, preparation: { firstKeptEntryId: "a3", previousSummary: previous, messagesToSummarize: [], turnPrefixMessages: [branch[4].message, branch[5].message], isSplitTurn: true, settings: { reserveTokens: 16384, keepRecentTokens: 20000 }, fileOps: { read: new Set(), written: new Set(), edited: new Set() } },
    runtime: { async summarize({ preparation, customInstructions }) { asked = customInstructions; return { summary: `${preparation.previousSummary}${MARK}## Original Request\nprefix two`, firstKeptEntryId: "a3", tokensBefore: 1, usage: { output: 12 }, details: { readFiles: [], modifiedFiles: [] }, callOutputs: { turnPrefix: 12 } }; } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  check("a split turn with no history call keeps the model's summary, with no condense ask", m.path === "model" && m.historyCall === false && m.condensed === false && asked === undefined && out.compaction.summary.includes("prefix two"), JSON.stringify(m));
  check("a split turn with no history call records the earlier history's tokens", m.historyTokens === Math.ceil(history.length / 4), `${m.historyTokens}`);
}
// A summary whose usage is mostly reasoning: its written tokens are what counts. The earlier summary wrote 3,000
// tokens in 12,000 characters (a ratio of 1) and reasoned 60,000 more. Counted with the reasoning, its ratio would be
// held at 2.5: its history (3,000 tokens, under half of 13,107) would read 7,500 and draw a condense ask, and what is
// kept (about 15,500 tokens with the system prompt) would read over the 32,768 window.
{
  const prev = "## Goal\n" + "the qa run checked the endpoint. ".repeat(400).slice(0, 12000 - 8);
  const branch = [{ id: "k0", type: "compaction", summary: prev, fromHook: true, usage: { output: 63000, reasoning: 60000 }, details: { readFiles: [], modifiedFiles: [] } },
    msg("u1", "user", "TURN-01 hello, please check the endpoint"), msg("a1", "assistant", [{ type: "text", text: "Checked: it returns 200." }]),
    msg("u2", "user", "TURN-02 and the latency?"), msg("a2", "assistant", [{ type: "text", text: "About 40 ms." + " detail".repeat(300) }])];
  let asked;
  const out = await run({ branch, live: false, model: { contextWindow: 32768, maxTokens: 32768 }, system: "s".repeat(60000), preparation: { firstKeptEntryId: "u1", previousSummary: prev, messagesToSummarize: [{ role: "user", content: "x" }], turnPrefixMessages: [], settings: { reserveTokens: 16384, keepRecentTokens: 20000 } },
    runtime: { async summarize({ customInstructions }) { asked = customInstructions; return { summary: "## Goal\nUpdated short summary.", firstKeptEntryId: "u1", tokensBefore: 1, usage: { output: 9000, reasoning: 8990 }, details: { readFiles: [], modifiedFiles: [] }, callOutputs: { history: 10 } }; } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  check("an earlier summary whose usage is mostly reasoning gives its written ratio, not a clamped one", m.path === "model" && !m.ratioClamped, JSON.stringify(m));
  check("an earlier summary whose usage is mostly reasoning draws no false condense ask", m.condensed === false && asked === undefined, `condensed ${m.condensed}, asked ${JSON.stringify(asked)}`);
  check("an earlier summary whose usage is mostly reasoning gives no false over-window cut", !m.oversizedTurnLeftOut && out?.compaction?.firstKeptEntryId === "u1", JSON.stringify(m.oversizedTurnLeftOut));
}
// The same at the check's own call site: a new summary with no per-call count, 10,000 tokens written in 40,000
// characters plus 90,000 reasoned. Counted with the reasoning it would read 25,000, over its 13,107: a false fallback.
{
  const branch = [msg("u1", "user", "TURN-01 hello"), msg("a1", "assistant", [{ type: "text", text: "Hello." }])];
  const summary = "## Goal\n" + "the qa run checked the endpoint. ".repeat(1300).slice(0, 40000 - 8);
  const out = await run({ branch, live: false, model: { contextWindow: 131072, maxTokens: 32768 }, preparation: { firstKeptEntryId: "u1", previousSummary: undefined, messagesToSummarize: [{ role: "user", content: "x" }], turnPrefixMessages: [], settings: { reserveTokens: 16384, keepRecentTokens: 20000 } },
    runtime: { async summarize() { return { summary, firstKeptEntryId: "u1", tokensBefore: 1, usage: { output: 100000, reasoning: 90000 }, details: { readFiles: [], modifiedFiles: [] } }; } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  check("a new summary whose usage is mostly reasoning is measured by what it wrote: no false over-budget", m.path === "model" && Math.abs(m.historyTokens - 10000) <= 10 && m.historyTokens <= m.historyBudget, `${m.path} ${m.cause ?? ""} history ${m.historyTokens} of ${m.historyBudget}`);
}
// The ratio is held to its range at both ends, and the log names the raw value.
for (const [raw, used] of [[0.5, 1], [4, 2.5]]) {
  const prev = "## Goal\n" + "word ".repeat(400);
  const branch = [{ id: "k0", type: "compaction", summary: prev, fromHook: true, usage: { output: Math.round((prev.length / 4) * raw) }, details: { readFiles: [], modifiedFiles: [] } }, msg("u1", "user", "TURN-01 hello")];
  const out = await run({ branch, live: false, preparation: { firstKeptEntryId: "u1", previousSummary: prev, messagesToSummarize: [{ role: "user", content: "x" }], turnPrefixMessages: [], settings: { reserveTokens: 16384, keepRecentTokens: 20000 } },
    runtime: { async summarize() { return { summary: "## Goal\nshort", firstKeptEntryId: "u1", tokensBefore: 1, usage: { output: 4 }, details: { readFiles: [], modifiedFiles: [] }, callOutputs: { history: 4 } }; } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  const lines = exec.piCompactionLogLines({ type: "compaction_end", reason: "threshold", result: out?.compaction });
  check(`a summary ratio of ${raw} is held to ${used} and logged with its raw value`, Math.abs((m.ratioClamped?.raw ?? 0) - raw) < 0.05 && m.ratioClamped?.used === used && lines.some((l) => l.includes(`ratio ${raw.toFixed(2)} is outside 1 to 2.5, so ${used.toFixed(2)} was used`)), `${JSON.stringify(m.ratioClamped)} ${JSON.stringify(lines)}`);
}
// A turn stopped between a call and its result, between turns: what is kept starts on a request, never on the call or
// the result without it. When the stopped turn fits, it is kept from its request; when it doesn't, nothing is kept.
for (const size of [4000, 120000]) {
  const branch = [msg("u1", "user", "TURN-01 " + "w ".repeat(40000)), msg("a1", "assistant", [{ type: "text", text: "done" }]),
    msg("u2", "user", "TURN-02 read it"), call("a2", "c2"), result("r2", "c2", size)];
  const out = await run({ branch, live: false, preparation: { firstKeptEntryId: "u1", previousSummary: undefined, messagesToSummarize: [], turnPrefixMessages: [], settings: { reserveTokens: 16384, keepRecentTokens: 20000 } },
    runtime: { async summarize() { throw new Error("Summarization failed: generation hit the token cap and the summary is incomplete"); } } });
  const kept = out?.compaction?.firstKeptEntryId;
  const m = out?.compaction?.details?.mindstone ?? {};
  const lines = exec.piCompactionLogLines({ type: "compaction_end", reason: "overflow", result: out?.compaction }, "x");
  if (size === 4000) {
    check("between turns, a turn stopped between a call and its result that fits is kept from its request", m.path === "fallback" && kept === "u2" && m.keptNothing === undefined, `first kept ${kept}`);
    check("a between-turns fallback is logged as keeping whole turns", lines.some((l) => l.includes("kept the newest whole turns that fit")), JSON.stringify(lines));
  } else {
    check("between turns, a turn stopped between a call and its result that doesn't fit: nothing is kept, never the call or its result without its request", m.path === "fallback" && kept === null && m.keptNothing === true && m.leftOut?.messages === 5, `first kept ${kept} ${JSON.stringify(m)}`);
  }
}
// The fallback's room is bounded by the window, less the system prompt, the tools and the summary.
{
  const branch = [msg("u1", "user", "TURN-01 FILL")];
  for (let i = 1; i <= 6; i += 1) branch.push(call(`a${i}`, `c${i}`), result(`r${i}`, `c${i}`, 4000));
  const tools = [{ name: "read", description: "d".repeat(2000), parameters: {} }];
  const out = await run({ branch, model: { contextWindow: 12000, maxTokens: 4096 }, system: "s".repeat(16000), tools, preparation: { firstKeptEntryId: "a4", previousSummary: "## Goal\n" + "g".repeat(4000), messagesToSummarize: [], turnPrefixMessages: [], settings: { reserveTokens: 4000, keepRecentTokens: 20000 } },
    runtime: { async summarize() { throw new Error("Summarization failed: generation hit the token cap and the summary is incomplete"); } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  // 12,000 less 4,096, the system prompt (4,000), the tools (about 520) and the summary (about 1,060): room for two exchanges of about 1,010.
  const kept = 6 - (m.omittedEntryIds?.length ?? 0) / 2;
  check("the fallback's room is bounded by the window with the system prompt, tools and summary", m.path === "fallback" && kept >= 1 && kept <= 2 && out.compaction.firstKeptEntryId === "u1", `kept ${kept} exchanges, ${JSON.stringify(m.omittedEntryIds)}`);
}
// What Pi keeps after a cut is bounded by the window when the session is built, as Pi reads its settings: a per-model
// setting wins over the plain one (settings-manager.ts, getCompactionTokenSetting). A 32,768 window less a 20,000
// reserve leaves 12,768: half is 6,384. A per-model reserve of 28,000 leaves 4,768: half is 2,384.
{
  const settings = ({ keep, modelKeep, modelReserve }) => {
    let applied;
    return { applied: () => applied, getCompactionEnabled: () => true,
      getCompactionReserveTokens: (model) => (model && modelReserve !== undefined ? modelReserve : 20000),
      getCompactionKeepRecentTokens: (model) => (model && modelKeep !== undefined ? modelKeep : keep),
      applyOverrides(overrides) { applied = overrides; } };
  };
  const model = { provider: "stub", id: "small", contextWindow: 32768 };
  const apply = (manager) => { exec.applyPiSessionCompactionSettings({ settingsManager: manager, compaction: { reserveTokens: 20000, reserveTokensFloor: 0 }, model }); return manager.applied()?.compaction ?? {}; };
  const plain = apply(settings({ keep: 20000 }));
  check("the keep-recent room is bounded to half the window's threshold", plain.keepRecentTokens === 6384, JSON.stringify(plain));
  const perModel = apply(settings({ keep: 5000, modelKeep: 20000 }));
  check("a per-model keep-recent setting is bounded the same way", perModel.modelOverrides?.["stub/small"]?.keepRecentTokens === 6384 && perModel.keepRecentTokens === undefined, JSON.stringify(perModel));
  const perModelReserve = apply(settings({ keep: 20000, modelReserve: 28000 }));
  check("a per-model reserve sets the bound", perModelReserve.keepRecentTokens === 2384, JSON.stringify(perModelReserve));
  const roomy = apply(settings({ keep: 4000 }));
  check("a keep-recent room already within the bound is left as it is", roomy.keepRecentTokens === undefined, JSON.stringify(roomy));
  // A per-model setting equal to the plain one is bounded too (Pi's per-model value wins over the plain one).
  const equal = apply(settings({ keep: 20000, modelKeep: 20000 }));
  check("a per-model keep-recent setting equal to the plain one is bounded too", equal.modelOverrides?.["stub/small"]?.keepRecentTokens === 6384 && equal.keepRecentTokens === 6384, JSON.stringify(equal));
  // The bound with the request's overhead, once the session has its system prompt and tools.
  check("the keep-recent bound leaves out the request's overhead", exec.piKeepRecentBound(32768, 20000, 4000) === 4384 && exec.piKeepRecentBound(16384, 20000, 9000) === 1846, `${exec.piKeepRecentBound(32768, 20000, 4000)} ${exec.piKeepRecentBound(16384, 20000, 9000)}`);
  const manager = settings({ keep: 20000 });
  exec.boundPiKeepRecentByOverhead({ settingsManager: manager, model: { provider: "stub", id: "small", contextWindow: 32768 }, overheadTokens: 4000 });
  const bounded = manager.applied()?.compaction ?? {};
  // 32,768 less the 20,000 reserve, the 4,000 overhead and Pi's 4,096, halved: 2,336.
  check("once the session exists, the keep-recent room is bounded with its overhead and Pi's 4,096, plain and per model", bounded.keepRecentTokens === 2336 && bounded.modelOverrides?.["stub/small"]?.keepRecentTokens === 2336 && bounded.reserveTokens === undefined, JSON.stringify(bounded));
}
// A split turn with no history call: its usage counts only the turn prefix, so only the prefix is measured. An
// earlier summary at a ratio of 1.4 and a prefix written at 1.4: no clamp, and the session's ratio stays 1.4.
{
  const history = "## Goal\nThe QA run." + " the qa run checked the endpoint and noted the follow-up".repeat(300);
  const prefix = "## Original Request\n" + "the turn read the two files and noted the endpoint ".repeat(8);
  const branch = [{ id: "k0", type: "compaction", summary: history, fromHook: true, usage: { output: Math.round((history.length / 4) * 1.4) }, details: { readFiles: [], modifiedFiles: [], mindstone: { path: "model", historyTokens: Math.round((history.length / 4) * 1.4) } } },
    msg("u1", "user", "TURN-05 FILL"), call("a1", "c1"), result("r1", "c1", 4000), call("a2", "c2"), result("r2", "c2", 4000)];
  const out = await run({ branch, preparation: { firstKeptEntryId: "a2", previousSummary: history, messagesToSummarize: [], turnPrefixMessages: [branch[2].message, branch[3].message], isSplitTurn: true, settings: { reserveTokens: 16384, keepRecentTokens: 20000 } },
    runtime: { async summarize({ preparation }) { const summary = `${preparation.previousSummary}${MARK}${prefix}`; return { summary, firstKeptEntryId: "a2", tokensBefore: 1, usage: { output: Math.round((prefix.length / 4) * 1.4) }, details: { readFiles: [], modifiedFiles: [] } }; } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  const lines = exec.piCompactionLogLines({ type: "compaction_end", reason: "threshold", result: out?.compaction });
  check("a split summary with no history call logs no false ratio clamp", m.historyCall === false && !m.ratioClamped && !lines.some((l) => l.includes("token ratio")), `${JSON.stringify(m.ratioClamped)} ${JSON.stringify(lines)}`);
  const after = ext.sessionSummaryRatio([...branch, { id: "k1", type: "compaction", ...out.compaction, fromHook: true }]);
  check("a split summary with no history call leaves the session's ratio as it was", after && Math.abs(after.used - 1.4) < 0.05 && after.used === after.raw, JSON.stringify(after));
}
// A request over the window only once its tools and the summary are counted is named too large. With the summary
// failing on Pi's overflow recovery of the refused attempt, nothing is compacted (no entry, the earlier turn not
// left out), and only the request itself is left out of what later turns send.
const tooLargeCase = async (how) => {
  const branch = [msg("u0", "user", "TURN-00 hi"), msg("a0", "assistant", [{ type: "text", text: "ok" }]), msg("u1", "user", "TURN-01 " + "q".repeat(32000))];
  const tools = [{ name: "read", description: "d".repeat(16000), parameters: {} }];
  let noted;
  const omitted = [];
  const out = await run({ ...how, branch, model: { contextWindow: 20000, maxTokens: 4096 }, system: "s".repeat(1000), tools, preparation: { firstKeptEntryId: "u1", previousSummary: "## Goal\n" + "g".repeat(16000), messagesToSummarize: [{ role: "user", content: "x" }], turnPrefixMessages: [], settings: { reserveTokens: 4000, keepRecentTokens: 20000 } },
    runtime: { async summarize() { throw new Error("Summarization failed: generation hit the token cap and the summary is incomplete"); }, requestTooLarge(size) { noted = size; }, omit(ids) { omitted.push(...ids); } } });
  return { out, noted, omitted, detail: JSON.stringify({ out: out?.cancel ?? Boolean(out?.compaction), omitted, noted }) };
};
{
  const { out, noted, omitted } = await tooLargeCase({ reason: "overflow", willRetry: true });
  // 8,007 (the request) + 250 (system) + 4,096 is under 20,000; with about 4,015 of tools and 4,052 of summary it is over.
  check("a request over the window only with its tools and the summary is named too large", noted?.window === 20000 && noted.tokens > 0, JSON.stringify(noted));
  check("a request too large on its own, its summary failing: no compaction, nothing earlier left out, only the request set aside from later turns", out?.cancel === true && !out.compaction && JSON.stringify(omitted) === JSON.stringify(["u1"]), JSON.stringify({ out: out?.cancel ?? Boolean(out?.compaction), omitted }));
}
// The same request where Pi goes on after a cancel: at its threshold between tool calls or after the run
// (reason threshold), and after an answered turn that overflowed (overflow with no retry). Nothing is compacted, and
// nothing is left out or noted: the request (or the answered turn) stays in view, and a refusal comes back as overflow.
{
  const threshold = await tooLargeCase({ reason: "threshold", willRetry: false });
  check("a request too large on its own at the threshold (the run goes on): no compaction, nothing left out, no too-long note", threshold.out?.cancel === true && !threshold.out.compaction && threshold.omitted.length === 0 && threshold.noted === undefined, threshold.detail);
  const answered = await tooLargeCase({ reason: "overflow", willRetry: false });
  check("a request too large on its own after an answered turn (overflow, no retry): no compaction, the answered turn not left out, no too-long note", answered.out?.cancel === true && !answered.out.compaction && answered.omitted.length === 0 && answered.noted === undefined, answered.detail);
}
// The too-large check sizes the summary as the fallback would send it (the previous summary and its note,
// about 200 characters), so a request in the band of about 50 tokens between the two gets the too-long note instead of a
// fallback that would leave earlier turns out and still overflow. Window 20,000 less Pi's 4,096: 15,904. The system
// prompt is 1,000 tokens, the tools 0, the summary 2,050 with its note (2,000 without). A request of 12,881 tokens
// (51,504 characters and its role's 4, / 4, + 4) is over with the note (15,931) and under without it (15,881); one of
// 12,851 fits either way (15,901).
{
  const band = async (chars) => {
    const branch = [msg("u0", "user", "TURN-00 hi"), msg("a0", "assistant", [{ type: "text", text: "ok" }]), msg("u1", "user", "TURN-01 " + "q".repeat(chars - 8))];
    let noted;
    const omitted = [];
    const out = await run({ reason: "overflow", willRetry: true, branch, model: { contextWindow: 20000, maxTokens: 4096 }, system: "s".repeat(4000), tools: [], preparation: { firstKeptEntryId: "u1", previousSummary: "## Goal\n" + "g".repeat(7992), messagesToSummarize: [{ role: "user", content: "x" }], turnPrefixMessages: [], settings: { reserveTokens: 4000, keepRecentTokens: 20000 } },
      runtime: { async summarize() { throw new Error("Summarization failed: generation hit the token cap and the summary is incomplete"); }, requestTooLarge(size) { noted = size; }, omit(ids) { omitted.push(...ids); } } });
    return { out, noted, omitted };
  };
  const over = await band(51504);
  check("a request over the window only with the fallback's note line gets the too-long note, and nothing is compacted", over.noted?.tokens === 15931 && over.noted.window === 20000 && over.out?.cancel === true && !over.out.compaction && JSON.stringify(over.omitted) === JSON.stringify(["u1"]), JSON.stringify({ noted: over.noted, out: over.out?.cancel ?? over.out?.compaction?.details?.mindstone?.path, omitted: over.omitted }));
  const under = await band(51384);
  check("a request that fits with the fallback's note line takes the fallback, with no too-long note", under.noted === undefined && under.out?.compaction?.details?.mindstone?.path === "fallback", JSON.stringify({ noted: under.noted, out: under.out?.cancel ?? under.out?.compaction?.details?.mindstone?.path }));
}
// Between turns, a kept set over the window only with its tools and the summary takes the whole-turns cut, and
// that cut keeps what fallbackRoom leaves (20,000 less 4,096, 250, about 4,010 and 4,002: about 7,640), not Pi's 20,000.
{
  const branch = [msg("u1", "user", "TURN-01 " + "a".repeat(18000)), msg("a1", "assistant", [{ type: "text", text: "ok" }]), msg("u2", "user", "TURN-02 " + "b".repeat(18000)), msg("a2", "assistant", [{ type: "text", text: "ok" }])];
  const tools = [{ name: "read", description: "d".repeat(16000), parameters: {} }];
  const summary = "## Goal\n" + "g".repeat(16000);
  const out = await run({ branch, live: false, model: { contextWindow: 20000, maxTokens: 32768 }, system: "s".repeat(1000), tools, preparation: { firstKeptEntryId: "u1", previousSummary: undefined, messagesToSummarize: [{ role: "user", content: "x" }], turnPrefixMessages: [], settings: { reserveTokens: 16384, keepRecentTokens: 20000 } },
    runtime: { async summarize() { return { summary, firstKeptEntryId: "u1", tokensBefore: 1, usage: { output: Math.ceil(summary.length / 4) }, details: { readFiles: [], modifiedFiles: [] }, callOutputs: { history: Math.ceil(summary.length / 4) } }; } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  check("between turns, a kept set over the window only with its tools and the summary takes the whole-turns cut", m.path === "model" && Boolean(m.oversizedTurnLeftOut), JSON.stringify(m));
  check("the whole-turns cut keeps what fallbackRoom leaves, not Pi's keep-recent room", out?.compaction?.firstKeptEntryId === "u2", `first kept ${out?.compaction?.firstKeptEntryId}`);
}
// Each compaction carries the earlier one's read and modified file lists.
{
  const branch = [{ id: "k0", type: "compaction", summary: "## Goal\nearlier", firstKeptEntryId: "u1", fromHook: true, details: { readFiles: ["notes/r.txt"], modifiedFiles: ["src/m.ts"] } }, msg("u1", "user", "TURN-01 hi"), msg("a1", "assistant", [{ type: "text", text: "ok" }])];
  const out = await run({ branch, live: false, preparation: { firstKeptEntryId: "u1", previousSummary: "## Goal\nearlier", messagesToSummarize: [{ role: "user", content: "x" }], turnPrefixMessages: [], settings: { reserveTokens: 16384, keepRecentTokens: 20000 }, fileOps: { read: new Set(), written: new Set(), edited: new Set() } },
    runtime: { async summarize() { throw new Error("Summarization failed: generation hit the token cap and the summary is incomplete"); } } });
  const d = out?.compaction?.details ?? {};
  check("a compaction carries the earlier one's read files", (d.readFiles ?? []).includes("notes/r.txt"), JSON.stringify(d.readFiles));
  check("a compaction carries the earlier one's modified files", (d.modifiedFiles ?? []).includes("src/m.ts"), JSON.stringify(d.modifiedFiles));
}
// Between turns, an answered turn too big for the room (a paste the provider took and answered), and
// Pi's cut keeping it: not even the newest whole turn fits, so nothing is kept (null), never its answer without its
// question; recorded and logged. The same through the model's summary when what Pi keeps is over the window. And the
// sentence the next turn opens with reads the session: the answered request set aside gets no previous-message clause;
// the same request whose reply stopped at the window, or wrote nothing, does.
{
  const answeredBranch = (reply) => [msg("u1", "user", "TURN-01 hi"), msg("a1", "assistant", [{ type: "text", text: "ACK TURN-01" }], { stopReason: "stop" }),
    msg("u2", "user", "TURN-02 " + "p".repeat(120000)), reply];
  const branch = answeredBranch(msg("a2", "assistant", [{ type: "text", text: "ACK TURN-02" }], { stopReason: "stop" }));
  const preparation = { firstKeptEntryId: "u2", previousSummary: undefined, messagesToSummarize: [branch[0].message, branch[1].message], turnPrefixMessages: [], settings: { reserveTokens: 16384, keepRecentTokens: 20000 } };
  const model = { contextWindow: 32768, maxTokens: 8192 };
  const out = await run({ branch, live: false, model, preparation, runtime: { async summarize() { throw new Error("Summarization failed: generation hit the token cap and the summary is incomplete"); } } });
  const m = out?.compaction?.details?.mindstone ?? {};
  const lines = exec.piCompactionLogLines({ type: "compaction_end", reason: "threshold", result: out?.compaction }, "x");
  check("between turns, when not even the newest whole turn fits, the fallback keeps nothing, never its answer without its question", m.path === "fallback" && out?.compaction?.firstKeptEntryId === null && m.keptNothing === true && m.leftOut?.messages === 4 && lines.some((l) => l.includes("kept nothing (not even the newest whole turn fit")), `${out?.compaction?.firstKeptEntryId} ${JSON.stringify(m)} ${JSON.stringify(lines)}`);
  const viaModel = await run({ branch, live: false, model, preparation,
    runtime: { async summarize() { return { summary: "## Goal\nshort", firstKeptEntryId: "u2", tokensBefore: 1, usage: { output: 4 }, details: { readFiles: [], modifiedFiles: [] }, callOutputs: { history: 4 } }; } } });
  const vm = viaModel?.compaction?.details?.mindstone ?? {};
  const viaLines = exec.piCompactionLogLines({ type: "compaction_end", reason: "threshold", result: viaModel?.compaction });
  check("between turns, when what Pi keeps is over the window and not even the newest whole turn fits, the summary's compaction keeps nothing", vm.path === "model" && viaModel?.compaction?.firstKeptEntryId === null && vm.keptNothing === true && Boolean(vm.oversizedTurnLeftOut) && viaLines.some((l) => l.includes("nothing was kept")), `${viaModel?.compaction?.firstKeptEntryId} ${JSON.stringify(vm)} ${JSON.stringify(viaLines)}`);
  // The compaction as Pi appends it: a null first kept entry points at the compaction itself. (Never throws when there
  // is no compaction: the checks fail, and every later unit still runs.)
  const appended = (b, result) => [...b, { id: "k1", type: "compaction", summary: result?.compaction?.summary ?? "", firstKeptEntryId: "k1", fromHook: true, details: result?.compaction?.details ?? {} }, msg("u3", "user", "TURN-03 next")];
  const saidAfter = (b) => { const r = ext.turnSetAside(appended(b, out), b.length); return r ? exec.piSetAsideSentence(r) : "(none)"; };
  check("set-aside sentence: an answered request set aside gets no previous-message clause", saidAfter(branch) === "To make room, the model no longer sees the 2 earliest turns of this conversation. They are still saved in the conversation.", saidAfter(branch));
  const unanswered = [msg("a2", "assistant", [{ type: "text", text: "Certainly" }], { stopReason: "length" }), msg("a2", "assistant", [{ type: "text", text: " " }], { stopReason: "stop" }), msg("a2", "assistant", [{ type: "text", text: "partial" }], { stopReason: "aborted" })];
  const clauses = unanswered.map((reply) => saidAfter(answeredBranch(reply)));
  check("set-aside sentence: a request set aside whose reply stopped at the window, wrote nothing or was stopped keeps the clause", clauses.every((c) => c === "To make room, the model no longer sees 2 turns of this conversation. They are still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer."), JSON.stringify(clauses));
  {
    const fb = (id, firstKeptEntryId, extra = {}) => ({ id, type: "compaction", summary: "s", firstKeptEntryId, fromHook: true, details: { mindstone: { path: "fallback", cause: "summary_failed", leftOut: { messages: 2, user: 1, assistant: 1, toolResults: 0, other: 0, currentTurn: 0 }, ...extra } } });
    const midRun = [msg("u1", "user", "TURN-01"), msg("a1", "assistant", [{ type: "text", text: "ACK TURN-01" }], { stopReason: "stop" }), msg("u2", "user", "TURN-02"), call("a2", "c2"), result("r2", "c2", 100),
      fb("k5", "u2"), msg("a3", "assistant", [{ type: "text", text: "ACK TURN-02" }], { stopReason: "stop" })];
    const before = midRun.length;
    midRun.push(fb("k9", "k9", { betweenTurns: true, keptNothing: true }), msg("u3", "user", "TURN-03"));
    const r = ext.turnSetAside(midRun, before);
    const said = r ? exec.piSetAsideSentence(r) : "(none)";
    check("set-aside sentence: a request answered after a compaction written during its turn gets no previous-message clause", said === "To make room, the model no longer sees the 2 earliest turns of this conversation. They are still saved in the conversation.", said);
  }
}
// The gateway's compaction after a window-full note (windowFullCompaction).
{
  const turn = (n, ch) => [msg(`u${n}`, "user", `TURN-0${n} ` + ch.repeat(8000)), msg(`a${n}`, "assistant", [{ type: "text", text: "ok" }])];
  const k0 = { id: "k0", type: "compaction", summary: "## Goal\nearlier", firstKeptEntryId: "u1", fromHook: true, details: { readFiles: ["a.txt"], modifiedFiles: ["b.ts"] } };
  const tools1 = msg("a1", "assistant", [{ type: "toolCall", id: "t1", name: "read", arguments: { path: "c.txt" } }, { type: "toolCall", id: "t2", name: "write", arguments: { path: "d.ts" } }, { type: "toolCall", id: "t3", name: "edit", arguments: { path: "e.ts" } }]);
  const branch = [k0, msg("u1", "user", "TURN-01 " + "a".repeat(8000)), tools1, ...turn(2, "b"), msg("u3", "user", "TURN-03 " + "c".repeat(8000)), msg("a3", "assistant", [{ type: "text", text: "I" }])];
  const overhead = { system: 2000, tools: 0 };
  const estimate = 2000 + Math.ceil(("## Goal\nearlier".length + 200) / 4) + branch.slice(1).reduce((t, e) => t + Math.ceil(JSON.stringify(e.message.content).length / 4), 0);
  // The provider counted 1.8 times the characters / 4: the room is half of ((16,384 less Pi's 4,096) / 1.8 less the
  // overhead and summary), about 2,380: the newest turn (about 2,000) fits, two do not.
  const measured = ext.windowFullCompaction({ branch, window: 16384, promptTokens: Math.round(1.8 * estimate), overhead });
  const mm = measured.compaction?.details?.mindstone ?? {};
  const w = mm.windowFull ?? {};
  check("the gateway's compaction is sized from the provider's count: it keeps the newest turn that fits and sets aside the rest", measured.compaction?.firstKeptEntryId === "u3" && w.turns === 2 && w.measured === true && w.earliest === true && w.lastRequestSetAside === false && w.partialTurn === false && mm.cause === "window_full" && mm.path === "fallback", JSON.stringify(measured));
  check("the gateway's compaction keeps the earlier summary and adds one line of counts", measured.compaction?.summary?.startsWith("## Goal\nearlier\n\n[Left out without a summary (the model's window was full): ") === true, JSON.stringify(measured.compaction?.summary));
  const d = measured.compaction?.details ?? {};
  check("the gateway's compaction carries the earlier file lists and adds the ones it set aside (read, write and edit)", ["a.txt", "c.txt"].every((f) => d.readFiles?.includes(f)) && ["b.ts", "d.ts", "e.ts"].every((f) => d.modifiedFiles?.includes(f)), JSON.stringify(d));
  // With no count anywhere: characters / 4 with the overhead, and the window-full turn shows its request reached the
  // window (never sized from 0): about 2.0 times characters / 4 here, so the newest turn is kept and two are set aside.
  const unmeasured = ext.windowFullCompaction({ branch, window: 16384, promptTokens: 0, overhead });
  check("with no provider count, the gateway sizes from characters / 4 with the overhead, as at least the window, never from 0", unmeasured.compaction?.firstKeptEntryId === "u3" && unmeasured.compaction?.details?.mindstone?.windowFull?.measured === false && unmeasured.compaction.tokensBefore >= 16384, JSON.stringify(unmeasured.compaction?.details?.mindstone ?? unmeasured));
  const heavy = ext.windowFullCompaction({ branch, window: 16384, overhead: { system: 6000, tools: 0 } });
  check("with no provider count and a heavy overhead, the gateway sets more aside", heavy.compaction?.details?.mindstone?.leftOut?.user === 3 && heavy.compaction?.details?.mindstone?.windowFull?.measured === false, JSON.stringify(heavy.compaction?.details?.mindstone ?? heavy));
  // The provider counted 1.2 times characters / 4: the room is about 4,090, so the two newest turns are kept.
  const lighter = ext.windowFullCompaction({ branch, window: 16384, promptTokens: Math.round(1.2 * estimate), overhead });
  // Two notes in a row: once the gateway compacted after a note, a second note with no user turn since writes nothing.
  const written = { id: "k1", type: "compaction", ...measured.compaction, fromHook: true };
  const again = ext.windowFullCompaction({ branch: [...branch, written, msg("a4", "assistant", [{ type: "text", text: "I" }])], window: 16384, promptTokens: Math.round(1.8 * estimate), overhead });
  check("a second note with no new user turn doesn't compact again", again.skipped === "already_compacted", JSON.stringify(again));
  const later = ext.windowFullCompaction({ branch: [...branch, written, msg("u4", "user", "TURN-04 " + "d".repeat(8000)), msg("a4", "assistant", [{ type: "text", text: "I" }])], window: 16384, promptTokens: Math.round(1.8 * estimate), overhead });
  check("a note after a new user turn may compact again", later.skipped !== "already_compacted", JSON.stringify(later.skipped ?? "compacted"));
  check("the turn after the gateway's compaction reads what it set aside, once", ext.gatewaySetAside([...branch, written])?.turns === 2 && ext.gatewaySetAside([...branch, written, msg("u4", "user", "TURN-04")]) === undefined, JSON.stringify(ext.gatewaySetAside([...branch, written])));
  // A Pi summary (path "model") is not a gateway compaction: the reader passes over it to the gateway's, never
  // past a user turn, and says nothing for a Pi summary alone.
  const piSummary = { id: "k2", type: "compaction", summary: "## Goal\nPi's", firstKeptEntryId: "u3", fromHook: true, details: { mindstone: { path: "model", leftOut: { messages: 4, user: 2, assistant: 2, toolResults: 0, other: 0, currentTurn: 0 } } } };
  // A gateway compaction Pi's check before a prompt wrote (between turns, before the new request) is read in its range.
  const early = [msg("e1", "user", "TURN-01 " + "a".repeat(8000)), msg("ea1", "assistant", [{ type: "text", text: "ok" }]), msg("e2", "user", "TURN-02 hi"), msg("ea2", "assistant", [{ type: "text", text: "ok" }]),
    { id: "ek1", type: "compaction", summary: "x", firstKeptEntryId: "e2", fromHook: true, details: { mindstone: { path: "fallback", cause: "summary_failed", betweenTurns: true, leftOut: { messages: 2, user: 1, assistant: 1, toolResults: 0, other: 0, currentTurn: 0 } } } }, msg("e3", "user", "TURN-03 hi")];
  const earlyRead = ext.gatewaySetAside(early, { from: 4, to: 5 });
  check("a gateway compaction written before the turn's request is read in its range, and not past the request", ext.gatewaySetAside(early) === undefined && earlyRead !== undefined && exec.piSetAsideSentence(earlyRead) === "To make room, the model no longer sees the 1 earliest turn of this conversation. It is still saved in the conversation.", JSON.stringify(earlyRead ?? null));
  // One reply opens with one sentence over every gateway compaction since the previous turn's request (the
  // turn's reader, turnSetAside). Here one at the end of turn 2 set aside turn 1's request and first exchange, and one Pi's
  // check before the prompt wrote set aside the rest of turn 1: one turn, whole, said once. Read in two ranges, as before,
  // it was two sentences ("the 1 earliest turn" and "part of 1 turn"), counting turn 1 twice.
  const gw = (id, kept, messages) => ({ id, type: "compaction", summary: "x", firstKeptEntryId: kept, fromHook: true, details: { mindstone: { path: "fallback", cause: "summary_failed", leftOut: { messages, user: 0, assistant: messages, toolResults: 0, other: 0, currentTurn: 0 } } } });
  const twice = [msg("n1", "user", "TURN-01 read them"), call("na1", "nc1"), result("nr1", "nc1", 4000), call("na2", "nc2"), result("nr2", "nc2", 4000), msg("na3", "assistant", [{ type: "text", text: "done" }]),
    msg("n2", "user", "TURN-02 hi"), msg("na4", "assistant", [{ type: "text", text: "ok" }]), gw("ng1", "na2", 3), gw("ng2", "n2", 3), msg("n3", "user", "TURN-03 hi")];
  const twiceBefore = 9;
  const halves = [ext.gatewaySetAside(twice.slice(0, twiceBefore)), ext.gatewaySetAside(twice, { from: twiceBefore, to: 10 })].map((h) => (h ? exec.piSetAsideSentence(h) : "(none)"));
  const once = ext.turnSetAside(twice, twiceBefore);
  check("one reply opens with one sentence: a turn two gateway compactions set aside, one before the prompt, is counted once", once !== undefined && exec.piSetAsideSentence(once) === "To make room, the model no longer sees the 1 earliest turn of this conversation. It is still saved in the conversation." && halves[0] === "To make room, the model no longer sees the 1 earliest turn of this conversation. It is still saved in the conversation." && halves[1] === "To make room, the model no longer sees part of 1 turn of this conversation. It is still saved in the conversation.", JSON.stringify({ once: once ? exec.piSetAsideSentence(once) : null, halves }));
  const earlyTurn = ext.turnSetAside(early, 4);
  check("the turn's reader takes in a gateway compaction Pi's check before the prompt wrote", earlyTurn !== undefined && exec.piSetAsideSentence(earlyTurn) === "To make room, the model no longer sees the 1 earliest turn of this conversation. It is still saved in the conversation." && ext.turnSetAside(early, 6) === undefined, JSON.stringify(earlyTurn ?? null));
  check("a Pi summary is not announced, and the reader passes over it to the gateway's compaction", ext.gatewaySetAside([...branch, piSummary]) === undefined && ext.gatewaySetAside([...branch, written, piSummary])?.turns === 2, JSON.stringify(ext.gatewaySetAside([...branch, piSummary]) ?? null));
  // The newest request before the latest compaction's first kept entry (Pi's own recovery summarized it)
  // counts as set aside: the note says to send it again, and the next turn's clause says so.
  const summarized = [msg("s1", "user", "TURN-01 hi"), msg("sa1", "assistant", [{ type: "text", text: "ok" }]), msg("s2", "user", "TURN-02 read them " + "p".repeat(8000)), call("sa2", "sc2"), result("sr2", "sc2", 8000),
    { id: "sk1", type: "compaction", summary: "## Goal\nPi summarized TURN-02's request", firstKeptEntryId: "sa2", fromHook: true, details: { mindstone: { path: "model" } } }, call("sa3", "sc3"), result("sr3", "sc3", 30000), msg("sa4", "assistant", [{ type: "text", text: "I" }])];
  const sw = ext.windowFullCompaction({ branch: summarized, window: 16384, overhead: { system: 6000, tools: 0 } });
  const sww = sw.compaction?.details?.mindstone?.windowFull ?? {};
  check("a newest request Pi summarized counts as set aside (not still in view)", sww.lastRequestSetAside === true && sww.partialTurn === true && sww.turns === 0 && exec.piWindowFullReply("made_room", { tokens: 16384, window: 16384, floor: true, requestSetAside: sww.lastRequestSetAside }) === "This conversation was too long for the model to answer: its last request was at least about 16,384 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Older messages have now been set aside to make room, so send your message again." && exec.piSetAsideSentence(sww) === "To make room, the model no longer sees part of 1 turn of this conversation. It is still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer.", JSON.stringify(sw.compaction?.details?.mindstone ?? sw));
  // The set-aside sentence, exactly, in each case (one function: piSetAsideSentence).
  const prefix1 = exec.piSetAsideSentence(lighter.compaction.details.mindstone.windowFull);
  check("set-aside sentence, prefix only, 1 turn", prefix1 === "To make room, the model no longer sees the 1 earliest turn of this conversation. It is still saved in the conversation.", prefix1);
  const prefix2 = exec.piSetAsideSentence(w);
  check("set-aside sentence, prefix only, 2 turns", prefix2 === "To make room, the model no longer sees the 2 earliest turns of this conversation. They are still saved in the conversation.", prefix2);
  // Not even the newest turn fits: everything is set aside, nothing is kept (no answer without its question).
  const alone = [msg("u1", "user", "TURN-01 " + "x".repeat(60000)), msg("a1", "assistant", [{ type: "text", text: "I" }])];
  const one = ext.windowFullCompaction({ branch: alone, window: 16384, overhead });
  const w1 = one.compaction?.details?.mindstone?.windowFull ?? {};
  const newest1 = exec.piSetAsideSentence(w1);
  // Alone in the window, the turn's own work filled it: the clause says to ask for less, never to send it again.
  check("set-aside sentence, the newest request among them, 1 turn (its own work filled the window)", newest1 === "To make room, the model no longer sees 1 turn of this conversation. It is still saved in the conversation. Your previous message was one of them: it needed more room than the model has, so it wasn't answered. Ask for less at a time.", newest1);
  check("when not even the newest turn fits, nothing is kept, and its own work filled the window", one.compaction?.firstKeptEntryId === null && w1.ownTurnOnly === true && w1.lastRequestSetAside === true, JSON.stringify(one.compaction?.details?.mindstone ?? one));
  const two = ext.windowFullCompaction({ branch: [msg("u0", "user", "TURN-00 hi"), msg("a0", "assistant", [{ type: "text", text: "ok" }]), ...alone], window: 16384, overhead });
  const w2 = two.compaction?.details?.mindstone?.windowFull ?? {};
  const newest2 = exec.piSetAsideSentence(w2);
  check("set-aside sentence, the newest request among them, 2 turns", newest2 === "To make room, the model no longer sees 2 turns of this conversation. They are still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer.", newest2);
  check("an earlier turn kept in the window means the turn's own work did not fill it alone", w2.ownTurnOnly === false, JSON.stringify(w2));
  // Turns after earlier ones an earlier compaction summarized are never called the earliest.
  const afterEarlier = [msg("u0", "user", "TURN-00 hi"), msg("a0", "assistant", [{ type: "text", text: "ok" }]), { ...k0, firstKeptEntryId: "u1" }, ...branch.slice(1)];
  const notFirst = ext.windowFullCompaction({ branch: afterEarlier, window: 16384, promptTokens: Math.round(1.8 * estimate), overhead });
  const wn = notFirst.compaction?.details?.mindstone?.windowFull ?? {};
  check("set-aside sentence after earlier summarized turns: never 'earliest'", wn.earliest === false && exec.piSetAsideSentence(wn) === "To make room, the model no longer sees 2 turns of this conversation. They are still saved in the conversation.", exec.piSetAsideSentence(wn));
  // Partial turns: what is set aside starts inside a turn whose request an earlier compaction already left out.
  const midTurn = (extra) => [msg("p1", "user", "TURN-01 read them"), call("pa1", "pc1"), result("pr1", "pc1", 8000), call("pa2", "pc2"), result("pr2", "pc2", 8000), { id: "pk0", type: "compaction", summary: "## Goal\nearlier", firstKeptEntryId: "pa1", fromHook: true, details: {} }, ...extra];
  const partOne = ext.windowFullCompaction({ branch: midTurn([msg("p2", "user", "TURN-02 hi"), msg("pa3", "assistant", [{ type: "text", text: "I" }])]), window: 16384, overhead: { system: 6000, tools: 0 } });
  const wp1 = partOne.compaction?.details?.mindstone?.windowFull ?? {};
  const textPartOne = exec.piSetAsideSentence(wp1);
  check("set-aside sentence, part of 1 turn, the newest request still in view: no previous-message clause", partOne.compaction?.firstKeptEntryId === "p2" && textPartOne === "To make room, the model no longer sees part of 1 turn of this conversation. It is still saved in the conversation.", `${partOne.compaction?.firstKeptEntryId} ${textPartOne}`);
  const partKept = ext.windowFullCompaction({ branch: midTurn([msg("p2", "user", "TURN-02 " + "b".repeat(8000)), msg("pa3", "assistant", [{ type: "text", text: "ok" }]), msg("p3", "user", "TURN-03 hi"), msg("pa4", "assistant", [{ type: "text", text: "I" }])]), window: 16384, overhead: { system: 6000, tools: 0 } });
  const textPartKept = exec.piSetAsideSentence(partKept.compaction?.details?.mindstone?.windowFull ?? {});
  check("set-aside sentence, 2 turns one of them in part, the newest request still in view", partKept.compaction?.firstKeptEntryId === "p3" && textPartKept === "To make room, the model no longer sees 2 turns of this conversation, one of them in part. They are still saved in the conversation.", `${partKept.compaction?.firstKeptEntryId} ${textPartKept}`);
  const partAll = ext.windowFullCompaction({ branch: midTurn([msg("p2", "user", "TURN-02 " + "b".repeat(8000)), msg("pa3", "assistant", [{ type: "text", text: "ok" }]), msg("p3", "user", "TURN-03 " + "c".repeat(60000)), msg("pa4", "assistant", [{ type: "text", text: "I" }])]), window: 16384, overhead: { system: 6000, tools: 0 } });
  const textPartAll = exec.piSetAsideSentence(partAll.compaction?.details?.mindstone?.windowFull ?? {});
  check("set-aside sentence, 3 turns one of them in part, the newest request among them", partAll.compaction?.firstKeptEntryId === null && textPartAll === "To make room, the model no longer sees 3 turns of this conversation, one of them in part. They are still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer.", `${partAll.compaction?.firstKeptEntryId} ${textPartAll}`);
  // What a context edit already left out is not counted as set aside by this compaction.
  const edited = [msg("u1", "user", "TURN-01 " + "a".repeat(8000)), call("a1", "c1"), result("r1", "c1", 8000), { id: "e1", type: "context_edit", targetId: "r1", replacement: null }, ...turn(2, "b"), msg("u3", "user", "TURN-03 hi"), msg("a3", "assistant", [{ type: "text", text: "I" }])];
  const ed = ext.windowFullCompaction({ branch: edited, window: 16384, overhead: { system: 6000, tools: 0 } });
  const lo = ed.compaction?.details?.mindstone?.leftOut ?? {};
  check("a message a context edit already left out isn't counted as set aside", lo.toolResults === 0 && lo.messages === 4 && lo.user === 2, JSON.stringify(lo));
  // The instructions and tools alone (with Pi's 4,096) over the window: nothing can make room, nothing is compacted.
  const over = ext.windowFullCompaction({ branch, window: 8192, overhead: { system: 3000, tools: 1500 } });
  check("instructions and tools with Pi's 4,096 over the window: no compaction, and the note says to choose a larger window", over.skipped === "overhead_over_window" && exec.piOverheadOverWindowReply({ tokens: over.overheadTokens, window: 8192, reserve: over.reserveTokens }) === `This model's window is too small for this agent's instructions and tools: they are about ${over.overheadTokens.toLocaleString("en-US")} tokens, and the model can take about 8,192 tokens in all, which leaves less than the 4,096 it keeps for its answer. Choose a model with a larger window.` && over.reserveTokens === 4096, JSON.stringify(over));
  // The gateway's line and its entry carry counts, ids and lengths only.
  const line = exec.piWindowFullCompactionLogLine(measured);
  check("the gateway's compaction line carries counts and ids only", /^\[mindstone\] \[compaction\] window_full: the gateway compacted after the note with no model call: it set aside 2 whole turns \(\d+ messages\), kept the newest whole turns from u3 within about \d+ tokens of the 16384-token window, sized from the provider's count of about \d+ prompt tokens$/.test(line) && !line.includes("aaaa"), line);
}
// The one rule for a window-full turn (piWindowFullTurn), over every known form, with Pi's own classifier.
{
  const overflow = await import(`${root}/vendor/pi/packages/ai/dist/utils/overflow.js`);
  const W = 16384;
  const u = (input, output, reasoning = 0, cacheRead = 0, cacheWrite = 0) => ({ input, output, cacheRead, cacheWrite, reasoning });
  const text = (t) => [{ type: "text", text: t }];
  const thought = [{ type: "thinking", thinking: "Thinking about the request ..." }];
  const rows = [
    ["a length stop with nothing written at a full window (usage)", { stopReason: "length", usage: u(16300, 0), content: [] }, "overflow"],
    ["a length stop with 1 token written ('Certainly', usage)", { stopReason: "length", usage: u(14000, 1), content: text("Certainly") }, "length_usage"],
    ["a length stop with 1 short token and no usage ('Sure')", { stopReason: "length", usage: u(0, 0), content: text("Sure") }, "length_no_usage"],
    ["llama.cpp's 400", { stopReason: "error", errorMessage: "400 request (17000 tokens) exceeds the available context size (16384 tokens), try increasing it", usage: u(0, 0), content: [] }, "overflow"],
    ["Ollama's 400", { stopReason: "error", errorMessage: "400 prompt too long; exceeded max context length by 600 tokens", usage: u(0, 0), content: [] }, "overflow"],
    ["a silent overflow (stop, input over the window)", { stopReason: "stop", usage: u(16500, 0), content: [] }, "overflow"],
    ["output less reasoning at most 1 token (usage)", { stopReason: "length", usage: u(14000, 300, 299), content: text("I") }, "length_usage"],
    ["a length stop with no usage that wrote thinking is not full", { stopReason: "length", usage: u(0, 0), content: [{ type: "thinking", thinking: "t".repeat(400) }] }, undefined],
    ["a call that called a tool is not full", { stopReason: "length", usage: u(14000, 1), content: [{ type: "toolCall", id: "x", name: "read", arguments: {} }] }, undefined],
    ["an answer cut at its cap with usage is not full", { stopReason: "length", usage: u(14000, 450), content: text("ACK " + "word ".repeat(400)) }, undefined],
    ["no usage and 9 characters ('Certainly') is not full", { stopReason: "length", usage: u(0, 0), content: text("Certainly") }, undefined],
    ["a rate limit is not full", { stopReason: "error", errorMessage: "429 rate limit exceeded", usage: u(0, 0), content: [] }, undefined],
    ["a finished answer is not full", { stopReason: "stop", usage: u(14000, 5), content: text("ACK TURN-01") }, undefined],
    ["a stop over the window that wrote a real answer is not full (the classifier isn't asked)", { stopReason: "stop", usage: u(16385, 40), content: text("a real answer") }, undefined],
    ["an overflow refusal after partial text is not full (the classifier isn't asked)", { stopReason: "error", errorMessage: "prompt too long; exceeded max context length by 5 tokens", usage: u(0, 0), content: text("partial") }, undefined],
    // A reasoning model's length stop is full only when the request and the output reached the window less Pi's 4,096
    // (12,288 here, #750). A stop that wrote 1 token or fewer in all stays full whatever the count.
    ["reasoning that spent its budget with room to spare is not full", { stopReason: "length", usage: u(3000, 8000, 8000), content: thought }, undefined],
    ["hidden reasoning that spent its budget with room to spare is not full (the classifier is asked)", { stopReason: "length", usage: u(3000, 8000, 8000), content: [] }, undefined],
    ["reasoning with 1 token of text and room to spare is not full", { stopReason: "length", usage: u(3000, 8000, 7999), content: text("I") }, undefined],
    ["reasoning that reached the window less Pi's 4,096 is full", { stopReason: "length", usage: u(12000, 288, 288), content: thought }, "length_usage"],
    ["reasoning 1 token under that line is not full", { stopReason: "length", usage: u(12000, 287, 287), content: thought }, undefined],
    ["cached tokens count toward the window", { stopReason: "length", usage: u(2000, 300, 300, 10000, 0), content: thought }, "length_usage"],
    ["cache writes count toward the window", { stopReason: "length", usage: u(2000, 300, 300, 0, 10000), content: thought }, "length_usage"],
    ["the output counts toward the window", { stopReason: "length", usage: u(10000, 2400, 2400), content: thought }, "length_usage"],
    ["a one-token stop with room to spare is still full", { stopReason: "length", usage: u(3000, 1), content: text("I") }, "length_usage"],
    ["a reasoning stop on a model with no known window is not full", { stopReason: "length", usage: u(3000, 8000, 8000), content: thought }, undefined, 0],
    ["a one-token stop on a model with no known window is still full", { stopReason: "length", usage: u(3000, 1), content: text("I") }, "length_usage", 0],
    ["reasoning reported above the output, with room to spare, is not full", { stopReason: "length", usage: u(3000, 100, 500), content: thought }, undefined],
    ["reasoning that spent a 262,144 model's budget in a short chat is not full", { stopReason: "length", usage: u(11168, 32768, 32768), content: thought }, undefined, 262144],
    // A reply budget Pi cut to fit the window (#755): the 5th element is the budget, the limit the request sent against
    // the session model's maxTokens. Each row is far under the line on a 65,536-token window (61,440), so only the cut
    // can make it full.
    ["reasoning that spent a budget Pi cut, room to spare by the provider's count, is full", { stopReason: "length", usage: u(3000, 8000, 8000), content: thought }, "length_usage", 65536, { sent: 8000, asked: 32768 }],
    ["hidden reasoning that spent a budget Pi cut is full (the classifier is asked)", { stopReason: "length", usage: u(3000, 8000, 8000), content: [] }, "length_usage", 65536, { sent: 8000, asked: 32768 }],
    ["reasoning that spent a budget Pi didn't cut is not full", { stopReason: "length", usage: u(3000, 8000, 8000), content: thought }, undefined, 65536, { sent: 8000, asked: 8000 }],
    ["reasoning 1 token short of a cut budget is not full", { stopReason: "length", usage: u(3000, 7999, 7999), content: thought }, undefined, 65536, { sent: 8000, asked: 32768 }],
    ["a provider cap below the model's maxTokens, with the budget not cut, is not full", { stopReason: "length", usage: u(3000, 16000, 16000), content: thought }, undefined, 65536, { sent: 32768, asked: 32768 }],
    ["OpenAI Responses' smallest budget of 16, all reasoning, is full", { stopReason: "length", usage: u(60000, 16, 16), content: thought }, "length_usage", 400000, { sent: 16, asked: 32768 }],
    ["a cut budget with 2 tokens of text is not full", { stopReason: "length", usage: u(3000, 8000, 7998), content: text("Hi") }, undefined, 65536, { sent: 8000, asked: 32768 }],
    ["no limit sent (OpenAI Codex) falls back to the line", { stopReason: "length", usage: u(3000, 8000, 8000), content: thought }, undefined, 65536, { sent: undefined, asked: 68000 }],
    ["a sent limit above the asked one is not a cut", { stopReason: "length", usage: u(3000, 9000, 9000), content: thought }, undefined, 65536, { sent: 9000, asked: 8000 }],
    ["a provider that writes past its cut budget is still full", { stopReason: "length", usage: u(3000, 9000, 9000), content: thought }, "length_usage", 65536, { sent: 8000, asked: 32768 }],
    ["no usage: a cut budget changes nothing", { stopReason: "length", usage: u(0, 0), content: [{ type: "thinking", thinking: "t".repeat(400) }] }, undefined, 65536, { sent: 8000, asked: 32768 }],
  ];
  for (const [name, message, expected, window = W, budget] of rows) {
    const got = exec.piWindowFullTurn(message, window, overflow.isContextOverflow, budget);
    check(`window-full rule: ${name}`, got === expected, `${got} (expected ${expected})`);
  }
  // The output limit a request sent, by the field each API writes it to (#755), and what isn't one.
  const limits = [
    ["OpenAI and Azure OpenAI Responses (max_output_tokens)", { model: "m", input: [], max_output_tokens: 16 }, 16],
    ["OpenAI-compatible completions (max_completion_tokens)", { model: "m", messages: [], max_completion_tokens: 8000 }, 8000],
    ["OpenAI-compatible completions and Anthropic (max_tokens)", { model: "m", messages: [], max_tokens: 8000 }, 8000],
    ["max_completion_tokens wins over max_tokens", { model: "m", messages: [], max_completion_tokens: 8000, max_tokens: 2000 }, 8000],
    ["Google and Vertex (config.maxOutputTokens)", { model: "m", contents: [], config: { maxOutputTokens: 8000 } }, 8000],
    ["Bedrock (inferenceConfig.maxTokens)", { modelId: "m", messages: [], inferenceConfig: { maxTokens: 8000 } }, 8000],
    ["Mistral (maxTokens)", { model: "m", messages: [], maxTokens: 8000 }, 8000],
    ["no limit (OpenAI Codex)", { model: "m", input: [] }, undefined],
    ["an empty request", {}, undefined],
    ["a limit of 0", { max_tokens: 0 }, undefined],
    ["a limit given as text", { max_tokens: "8000" }, undefined],
    ["a negative limit", { max_tokens: -1 }, undefined],
  ];
  for (const [name, payload, expected] of limits) {
    const got = exec.piSentOutputLimit(payload);
    check(`sent output limit: ${name}`, got === expected, `${got} (expected ${expected})`);
  }
  // The limit read for a message is the one in force when it ended: a later call's request doesn't change it, and the
  // next message's end takes the newer one. Each call goes through the session's stream function, as Pi's agent loop
  // sends it, with the agent's onPayload in its options; the stand-in sends one request per limit it is given.
  const guarded = () => {
    const agent = { streamFunction: async (model, context, options) => { for (const limit of context.limits) await options?.onPayload?.({ model: "m", messages: [], max_tokens: limit }, model); return {}; } };
    const sent = exec.guardPiSessionProviderPayloads({ agent });
    const call = (...limits) => agent.streamFunction({ provider: "fill", id: "fill-model" }, { limits }, { onPayload: agent.onPayload });
    return { sent, call };
  };
  {
    const { sent, call } = guarded();
    await call(8000);
    const before = sent.inForce();
    sent.messageEnded();
    await call(2000);
    const kept = sent.inForce();
    sent.messageEnded();
    const next = sent.inForce();
    check("sent output limit: the one in force at the message's end is kept when a later request is sent", before === undefined && kept === 8000 && next === 2000, JSON.stringify({ before, kept, next }));
  }
  // Pi's cache warmer replays a call's request with maxTokens 1 through that call's onPayload while its reply streams:
  // the call's limit stays the one its first request sent.
  {
    const { sent, call } = guarded();
    await call(8000, 1);
    sent.messageEnded();
    check("sent output limit: a cache warmer replay in the same call (maxTokens 1) doesn't replace the call's first limit", sent.inForce() === 8000, JSON.stringify({ inForce: sent.inForce() }));
  }
  // The log line for a length stop says what the rule counts: at most 1 token of text, the output with reasoning larger.
  {
    const line = exec.piMuteTurnLogLine({ tokens: 38000, window: 65536 }, "no_room", "length_usage");
    check("the note's log line for a length stop says at most 1 token of text, with reasoning the output larger", line === "[mindstone] [compaction] the turn ended without an answer (a length stop with at most 1 token of text written; with its reasoning, the output can be larger): its last request was about 38000 tokens of the model's window of 65536; it is answered with a note to start a new chat, split the request or attach it as a file", line);
  }
  // Without Pi's classifier (it failed to load): the length rules still hold, and a refusal is not guessed at.
  check("window-full rule without Pi's classifier: a 400 is not recognised, a length stop still is", exec.piWindowFullTurn(rows[3][1], W, undefined) === undefined && exec.piWindowFullTurn(rows[1][1], W, undefined) === "length_usage", "");
}
// Every note form, exactly (one function each in the executor): the size clause with and without a floor, the
// made_room advice with the request set aside or still in view, no_room, and the previous-message clause forms.
{
  const cases = [
    ["made_room, request set aside, a count", exec.piWindowFullReply("made_room", { tokens: 12844, window: 16384, requestSetAside: true }), "This conversation was too long for the model to answer: its last request was about 12,844 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Older messages have now been set aside to make room, so send your message again."],
    ["made_room, request set aside, a floor", exec.piWindowFullReply("made_room", { tokens: 16384, window: 16384, floor: true, requestSetAside: true }), "This conversation was too long for the model to answer: its last request was at least about 16,384 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Older messages have now been set aside to make room, so send your message again."],
    ["made_room, request still in view, a count", exec.piWindowFullReply("made_room", { tokens: 12844, window: 16384, requestSetAside: false }), "This conversation was too long for the model to answer: its last request was about 12,844 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Older messages were set aside to make room. Your message is still in view, so you don't need to send it again: reply with a short message, such as \"Go ahead\", to get the answer."],
    ["made_room, request still in view, a floor", exec.piWindowFullReply("made_room", { tokens: 16384, window: 16384, floor: true, requestSetAside: false }), "This conversation was too long for the model to answer: its last request was at least about 16,384 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Older messages were set aside to make room. Your message is still in view, so you don't need to send it again: reply with a short message, such as \"Go ahead\", to get the answer."],
    ["no_room, a count", exec.piWindowFullReply("no_room", { tokens: 12844, window: 16384 }), "This conversation is too long for the model to answer: its last request was about 12,844 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Start a new chat, or split the request into smaller parts or attach long text as a file."],
    ["no_room, a floor", exec.piWindowFullReply("no_room", { tokens: 16384, window: 16384, floor: true }), "This conversation is too long for the model to answer: its last request was at least about 16,384 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Start a new chat, or split the request into smaller parts or attach long text as a file."],
    ["own_turn", exec.piWindowFullReply("own_turn", { tokens: 1, window: 16384 }), "This request needs more room than the model has beside this agent's instructions and tools. Ask for less at a time, or choose a model with a larger window."],
    ["the instructions and tools at w8 (7,301 of 8,192)", exec.piWindowFullReply("overhead", { tokens: 0, window: 8192, overheadTokens: 7301, reserve: 4096 }), "This model's window is too small for this agent's instructions and tools: they are about 7,301 tokens, and the model can take about 8,192 tokens in all, which leaves less than the 4,096 it keeps for its answer. Choose a model with a larger window."],
    ["the instructions and tools over the window itself (11,062 of 8,192)", exec.piWindowFullReply("overhead", { tokens: 0, window: 8192, overheadTokens: 11062, reserve: 4096 }), "This model's window is too small for this agent's instructions and tools: they are about 11,062 tokens, and the model can take about 8,192 tokens in all, which leaves less than the 4,096 it keeps for its answer. Choose a model with a larger window."],
    ["the instructions and tools at a 4,096 window", exec.piWindowFullReply("overhead", { tokens: 0, window: 4096, overheadTokens: 7248, reserve: 4096 }), "This model's window is too small for this agent's instructions and tools: they are about 7,248 tokens, and the model can take about 4,096 tokens in all, which leaves less than the 4,096 it keeps for its answer. Choose a model with a larger window."],
    ["the instructions-and-tools note says the reserve the verdict subtracted (2,048 here), not a fixed 4,096", exec.piWindowFullReply("overhead", { tokens: 0, window: 8192, overheadTokens: 7301, reserve: 2048 }), "This model's window is too small for this agent's instructions and tools: they are about 7,301 tokens, and the model can take about 8,192 tokens in all, which leaves less than the 2,048 it keeps for its answer. Choose a model with a larger window."],
    ["a message too long on its own", exec.piRequestTooLargeReply({ tokens: 73783, window: 32768 }), "This message alone is too long for the model: with the model's instructions it is about 73,783 tokens, and the model can take about 32,768 tokens in all, including about 4,096 kept for its answer. Shorten it, or choose a model with a larger window."],
    ["no_room with the window unknown (no size, never 0)", exec.piWindowFullReply("no_room", { tokens: 0, window: 0, floor: true }), "This conversation is too long for the model to answer. Start a new chat, or split the request into smaller parts or attach long text as a file."],
    ["made_room with the window unknown (no size, never 0)", exec.piWindowFullReply("made_room", { tokens: 0, window: 0, floor: true, requestSetAside: true }), "This conversation was too long for the model to answer. Older messages have now been set aside to make room, so send your message again."],
    ["the sentence after an own_turn set-aside", exec.piSetAsideSentence({ turns: 1, lastRequestSetAside: true, ownTurnOnly: true }), "To make room, the model no longer sees 1 turn of this conversation. It is still saved in the conversation. Your previous message was one of them: it needed more room than the model has, so it wasn't answered. Ask for less at a time."],
    ["the sentence after a set-aside that wasn't its own turn's work", exec.piSetAsideSentence({ turns: 2, lastRequestSetAside: true, ownTurnOnly: false }), "To make room, the model no longer sees 2 turns of this conversation. They are still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer."],
    ["the sentence with whole turns and two in part", exec.piSetAsideSentence({ turns: 1, partialTurn: true, partialTurns: 2 }), "To make room, the model no longer sees 3 turns of this conversation, 2 of them in part. They are still saved in the conversation."],
    ["the sentence with only two turns in part", exec.piSetAsideSentence({ turns: 0, partialTurn: true, partialTurns: 2 }), "To make room, the model no longer sees parts of 2 turns of this conversation. They are still saved in the conversation."],
  ];
  for (const [name, got, want] of cases) check(`note text, exactly: ${name}`, got === want, `${JSON.stringify(got)} (expected ${JSON.stringify(want)})`);
  // No note can say 0 tokens: every note kind, with every size, window and overhead unknown (0) in turn.
  const zero = [];
  for (const note of ["made_room", "own_turn", "no_room", "overhead"]) {
    for (const tokens of [0, 12844]) for (const window of [0, 16384]) for (const overheadTokens of [0, 7248]) for (const floor of [false, true]) for (const requestSetAside of [false, true]) {
      const text = exec.piWindowFullReply(note, { tokens, window, floor, overheadTokens, requestSetAside });
      if (/\b0 tokens/.test(text)) zero.push(`${note} ${JSON.stringify({ tokens, window, overheadTokens, floor })}`);
    }
  }
  for (const tokens of [0, 73783]) for (const window of [0, 32768]) if (/\b0 tokens/.test(exec.piRequestTooLargeReply({ tokens, window }))) zero.push(`too large ${tokens} ${window}`);
  check("no note can say 0 tokens", zero.length === 0, zero.slice(0, 3).join("; "));
  check("note text, exactly: a size not known is said as at least the window", exec.piWindowFullReply("no_room", { tokens: 0, window: 16384 }) === "This conversation is too long for the model to answer: its last request was at least about 16,384 tokens, and the model can take about 16,384 tokens in all, including about 4,096 kept for its answer. Start a new chat, or split the request into smaller parts or attach long text as a file.", exec.piWindowFullReply("no_room", { tokens: 0, window: 16384 }));
  check("note text, exactly: the overhead note with its sizes unknown", exec.piWindowFullReply("overhead", { tokens: 0, window: 0, overheadTokens: 0 }) === "This model's window is too small for this agent's instructions and tools. Choose a model with a larger window.", exec.piWindowFullReply("overhead", { tokens: 0, window: 0, overheadTokens: 0 }));
  const log = exec.piMuteTurnLogLine({ tokens: 16384, window: 16384, floor: true }, "made_room", "overflow");
  check("the note's log line says a floor is at least about the size", log.includes("its last request was at least about 16384 tokens of the model's window of 16384"), log);
}
// B: the reply is taken from this turn only, never an earlier turn's answer.
{
  const earlier = [{ role: "user", content: "TURN-01" }, { role: "assistant", content: [{ type: "text", text: "ACK TURN-01" }] }, { role: "user", content: "TURN-02" }];
  check("the reply is never an earlier turn's answer", exec.piSessionFinalText({}, earlier) === "" && exec.piSessionFinalText({}, [...earlier, { role: "assistant", content: [{ type: "text", text: "ACK TURN-02" }] }]) === "ACK TURN-02", JSON.stringify(exec.piSessionFinalText({}, earlier)));
}
UNIT

CONTEXT_FILL_SMOKE="${SCRIPT_DIR}/smoke-context-fill.sh" node - "${TEMP_RUNTIME}" <<'NODE'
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
const note = /^\[Left out without a summary \(([^)]+)\): \d+ earlier messages? \(\d+ from the user, \d+ from the assistant, \d+ tool results?(, \d+ other)?\)(, \d+ of them from the turn in progress)?\.\]$/;

// Every conversation's requests were sent: curl's exit code for each turn (curl.tsv). No conversation expects curl to
// fail or time out, so any code but 0 is a request that wasn't sent or wasn't answered (an argument over the system's
// limit, a refused connection, a timeout after the machine slept), named as that and not as the product's answer.
for (const name of fs.readdirSync(root).filter((d) => fs.existsSync(`${root}/${d}/pids`)).sort()) {
  const file = `${root}/${name}/curl.tsv`;
  const codes = (fs.existsSync(file) ? fs.readFileSync(file, "utf8").split("\n").filter(Boolean) : []).map((l) => l.split("\t"));
  const bad = codes.filter(([, rc]) => rc !== "0").map(([n, rc]) => `turn ${n}: the request couldn't be sent (curl rc ${rc})`);
  check(`${name}: every request is sent`, codes.length > 0 && bad.length === 0, codes.length === 0 ? "no request was sent" : bad.slice(0, 3).join("; "));
}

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
  // The fallback left out the rest of turn 2 (its request was in Pi's summary) and turn 3's oldest tool
  // exchanges: the next turn opens with the sentence, exactly, then answers.
  check("b: the turn after the fallback opens with the set-aside sentence, exactly", answered(r, 4) === `To make room, the model no longer sees parts of 2 turns of this conversation. They are still saved in the conversation. ${"ACK TURN-04"}`, answered(r, 4));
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
  // Each compaction carries the file lists of the one before it (Pi carries them only for compactions it wrote).
  const dropped = [];
  for (let i = 1; i < r.compactions.length; i += 1) {
    const before = new Set(r.compactions[i - 1].details?.readFiles ?? []), now = new Set(r.compactions[i].details?.readFiles ?? []);
    for (const file of before) if (!now.has(file)) dropped.push(`${i}: ${file}`);
  }
  check(`${name}: each compaction carries the earlier one's file lists`, r.compactions.length > 1 && (r.compactions[0].details?.readFiles ?? []).length > 0 && dropped.length === 0, dropped.slice(0, 3).join("; ") || "no file lists to carry");
}
// c-ignore-short: a summary within its budget is kept, shrunk or not.
{
  const r = read("c-ignore-short");
  check("c-ignore-short: every turn answers", allAnswer(r, 10) === "", allAnswer(r, 10));
  const notModel = r.compactions.filter((c) => record(c).path !== "model");
  check("c-ignore-short: every compaction stays the model's", r.compactions.length >= 4 && notModel.length === 0, `${notModel.length} of ${r.compactions.length} not the model's: ${JSON.stringify(notModel.map((c) => record(c).cause))}`);
  const unshrunk = r.compactions.filter((c) => record(c).condensed && record(c).notShrunk);
  check("c-ignore-short: a condensed history that didn't shrink is accepted", unshrunk.length > 0 && unshrunk.every((c) => record(c).path === "model" && record(c).historyTokens <= record(c).historyBudget), `${unshrunk.length} such compactions`);
  check("c-ignore-short: the gateway logs the history that didn't shrink, before and after", r.log.some((l) => /\[mindstone\] \[compaction\] threshold: the condensed summary's history didn't shrink \(about \d+ tokens before, \d+ after\); it is within its budget and kept/.test(l)), "no such gateway log line");
}
// c-ignore-over
{
  const r = read("c-ignore-over");
  // Each fallback is said on the next turn (the first left out two turns and part of a third, each later one
  // two turns), then the turn answers its own request.
  const want = Array.from({ length: 18 }, (_, i) => `ACK TURN-${String(i + 1).padStart(2, "0")}`);
  want[5] = `To make room, the model no longer sees 3 turns of this conversation, one of them in part. They are still saved in the conversation. ${want[5]}`;
  for (const n of [8, 10, 12, 14, 16, 18]) want[n - 1] = `To make room, the model no longer sees 2 turns of this conversation. They are still saved in the conversation. ${want[n - 1]}`;
  const got = r.replies.map((x) => x.text);
  const wrong = want.map((w, i) => (got[i] === w ? undefined : `turn ${i + 1}: said ${JSON.stringify(got[i] ?? "(nothing)")}`)).filter(Boolean);
  check("c-ignore-over: every turn says exactly what it should", got.length === 18 && wrong.length === 0, wrong.slice(0, 2).join(" / ") || `${got.length} replies`);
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
// What every gateway compaction set aside, read from the session file alone (no compaction goes unsaid): for each turn,
// the messages the model was sent before a gateway compaction (path "fallback": no model call, messages left out) and
// not after it, over every such compaction since the turn before, each in its turn (whole when its request is among
// them). The sentence the turn must open with is built here from literal strings, never by the gateway's function.
const SENT_ASIDE = (n, one, many) => (n === 1 ? one : many);
const setAsideSentence = (s) => {
  let what, total;
  if (s.partial > 0) {
    total = s.turns + s.partial;
    what = s.turns === 0 ? (s.partial === 1 ? "part of 1 turn of this conversation" : `parts of ${s.partial} turns of this conversation`) : `${total} turns of this conversation, ${s.partial === 1 ? "one of them" : `${s.partial} of them`} in part`;
  } else {
    total = s.turns;
    what = s.earliest ? `the ${s.turns} earliest ${SENT_ASIDE(s.turns, "turn", "turns")} of this conversation` : `${s.turns} ${SENT_ASIDE(s.turns, "turn", "turns")} of this conversation`;
  }
  const saved = total === 1 ? "It is still saved in the conversation." : "They are still saved in the conversation.";
  const last = !s.lastRequest ? "" : s.ownTurn ? " Your previous message was one of them: it needed more room than the model has, so it wasn't answered. Ask for less at a time." : " Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer.";
  return `To make room, the model no longer sees ${what}. ${saved}${last}`;
};
const announcements = (r) => {
  const e = r.entries;
  const isUser = (x) => x?.type === "message" && x.message?.role === "user";
  const turnOf = (x) => Number((JSON.stringify(x.message.content).match(/TURN-(\d+)/) ?? [])[1]);
  const gateway = (x) => x.type === "compaction" && record(x).path === "fallback" && record(x).leftOut?.messages > 0;
  const keptStart = (i) => (e[i].firstKeptEntryId == null ? i + 1 : Math.max(0, e.findIndex((x) => x.id === e[i].firstKeptEntryId)));
  const by = (at) => {
    let prev = -1; for (let i = at - 1; i >= 0; i -= 1) if (e[i].type === "compaction") { prev = i; break; }
    const from = prev < 0 ? 0 : keptStart(prev);
    const own = new Set(record(e[at]).omittedEntryIds ?? []);
    const edits = new Set(e.slice(0, at).filter((x) => x.type === "context_edit" && x.replacement === null).map((x) => x.targetId));
    const msg = (i) => e[i].type === "message" && e[i].message?.role !== "system";
    const before = []; for (let i = from; i < at; i += 1) if (msg(i) && !(edits.has(e[i].id) && !own.has(e[i].id))) before.push(i);
    const kept = e[at].firstKeptEntryId == null ? at : e.findIndex((x) => x.id === e[at].firstKeptEntryId);
    return { from, before, gone: before.filter((i) => !(i >= kept && !edits.has(e[i].id))) };
  };
  const groups = new Map();
  e.forEach((x, at) => { if (!gateway(x)) return; const next = e.findIndex((y, i) => i > at && isUser(y)); const on = next >= 0 ? turnOf(e[next]) : 0; groups.set(on, [...(groups.get(on) ?? []), at]); });
  const out = new Map();
  for (const [on, ats] of groups) {
    const edits = new Set(e.slice(0, ats[0]).filter((x) => x.type === "context_edit" && x.replacement === null).map((x) => x.targetId));
    let newest = -1; for (let i = ats[0] - 1; i >= 0; i -= 1) if (isUser(e[i]) && !edits.has(e[i].id)) { newest = i; break; }
    const gone = new Set(); let summarized = false, anyBefore = false, noteOwn;
    for (const at of ats) {
      const b = by(at); b.gone.forEach((i) => gone.add(i)); if (b.before.some((i) => i < newest)) anyBefore = true;
      if (record(e[at]).cause !== "window_full") continue;
      if (b.gone.includes(newest)) noteOwn = !b.before.some((i) => i < newest);
      else if (newest >= 0 && newest < b.from) summarized = true;
    }
    const list = [...gone].sort((a, b) => a - b);
    const start = (i) => { for (let k = i; k >= 0; k -= 1) if (isUser(e[k])) return k; return -1; };
    const turns = new Map(); for (const i of list) { const t = start(i); turns.set(t, turns.get(t) === true || i === t); }
    const whole = [...turns.values()].filter(Boolean).length, partial = turns.size - whole;
    // An answered request (the session has a reply after it that stopped on its own with text, before these
    // compactions) gets no clause about the previous message.
    const answerEnd = e.findIndex((x, i) => i > newest && isUser(x));
    const answered = newest >= 0 && e.slice(newest + 1, answerEnd < 0 ? e.length : answerEnd).some((x) => x.type === "message" && x.message?.role === "assistant" && x.message?.stopReason === "stop" && Array.isArray(x.message.content) && x.message.content.some((part) => part?.type === "text" && typeof part.text === "string" && part.text.trim() !== ""));
    const requestOut = gone.has(newest) && !answered, lastRequest = requestOut || summarized;
    const earliest = partial === 0 && list.length > 0 && !e.slice(0, list[0]).some(isUser) && !lastRequest;
    out.set(on, setAsideSentence({ turns: whole, partial, earliest, lastRequest, ownTurn: requestOut && (noteOwn ?? !anyBefore) }));
  }
  return out;
};
// Every row: each turn after gateway compactions opens with the sentence the session shows, and no other turn opens
// with one (a reply's own words never start that way).
const announcedRight = (name) => {
  const r = read(name);
  const want = announcements(r);
  const wrong = [];
  for (const x of r.replies) {
    const sentence = want.get(x.n);
    if (sentence !== undefined ? !x.text.startsWith(`${sentence} `) : x.text.startsWith("To make" + " room")) wrong.push(`turn ${x.n}: ${JSON.stringify(x.text.slice(0, 160))}${sentence ? ` (wanted ${JSON.stringify(sentence)})` : ""}`);
  }
  check(`${name}: every gateway compaction that left messages out is said on the next turn, as the session shows it`, wrong.length === 0, wrong.slice(0, 2).join(" / "));
};
// What a user is told, exactly (#642): every note and sentence is built here from literal strings, and each row's
// replies are compared with these whole. The numbers come from the gateway's own log line for that turn (not text a
// user sees). No check matches a user-visible text by a pattern (the self-check at the end fails if one does).
const fmt = (n) => Number(n).toLocaleString("en-US");
const sizeClause = (tokens, window, floor) => `its last request was ${floor ? "at least about" : "about"} ${fmt(tokens)} tokens, and the model can take about ${fmt(window)} tokens in all, including about 4,096 kept for its answer`;
const TEXT = {
  madeRoom: (s) => `This conversation was too long for the model to answer: ${sizeClause(s.tokens, s.window, s.floor)}. Older messages have now been set aside to make room, so send your message again.`,
  madeRoomInView: (s) => `This conversation was too long for the model to answer: ${sizeClause(s.tokens, s.window, s.floor)}. Older messages were set aside to make room. Your message is still in view, so you don't need to send it again: reply with a short message, such as "Go ahead", to get the answer.`,
  noRoom: (s) => `This conversation is too long for the model to answer: ${sizeClause(s.tokens, s.window, s.floor)}. Start a new chat, or split the request into smaller parts or attach long text as a file.`,
  ownTurn: "This request needs more room than the model has beside this agent's instructions and tools. Ask for less at a time, or choose a model with a larger window.",
  overhead: (tokens, window) => `This model's window is too small for this agent's instructions and tools: they are about ${fmt(tokens)} tokens, and the model can take about ${fmt(window)} tokens in all, which leaves less than the 4,096 it keeps for its answer. Choose a model with a larger window.`,
  tooLarge: (tokens, window) => `This message alone is too long for the model: with the model's instructions it is about ${fmt(tokens)} tokens, and the model can take about ${fmt(window)} tokens in all, including about 4,096 kept for its answer. Shorten it, or choose a model with a larger window.`,
  partOfOne: "To make room, the model no longer sees part of 1 turn of this conversation. It is still saved in the conversation.",
  partOfOneSummarized: "To make room, the model no longer sees part of 1 turn of this conversation. It is still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer.",
  oneOwnTurn: "To make room, the model no longer sees 1 turn of this conversation. It is still saved in the conversation. Your previous message was one of them: it needed more room than the model has, so it wasn't answered. Ask for less at a time.",
  twoOwnTurn: "To make room, the model no longer sees 2 turns of this conversation. They are still saved in the conversation. Your previous message was one of them: it needed more room than the model has, so it wasn't answered. Ask for less at a time.",
  threeOwnTurn: "To make room, the model no longer sees 3 turns of this conversation. They are still saved in the conversation. Your previous message was one of them: it needed more room than the model has, so it wasn't answered. Ask for less at a time.",
  twoOnePart: "To make room, the model no longer sees 2 turns of this conversation, one of them in part. They are still saved in the conversation.",
};
const ack = (n) => `ACK TURN-${String(n).padStart(2, "0")}`;
// The sizes the gateway logged for each window-full note, in order (its log line, not the note).
const noteSizes = (r) => r.log.filter((l) => l.includes("[compaction] the turn ended without an answer")).map((l) => {
  const m = l.match(/its last request was (at least about|about) (\d+) tokens of the model's window of (\d+)/);
  return m ? { floor: m[1] === "at least about", tokens: Number(m[2]), window: Number(m[3]) } : { floor: false, tokens: NaN, window: NaN };
});
const overheadSizes = (r) => r.log.map((l) => l.match(/no compaction after the note: the instructions and tools alone are about (\d+) tokens/)).filter(Boolean).map((m) => Number(m[1]));
// A row's replies, each compared whole with what it should say.
const exactly = (name, want) => {
  const r = read(name);
  const got = r.replies.map((x) => x.text);
  const wrong = want.map((w, i) => (got[i] === w ? undefined : `turn ${i + 1}: said ${JSON.stringify(got[i] ?? "(nothing)")}, not ${JSON.stringify(w)}`)).filter(Boolean);
  check(`${name}: every turn says exactly what it should`, got.length === want.length && wrong.length === 0, wrong.slice(0, 2).join(" / ") || `${got.length} replies, not ${want.length}`);
};
// d-request, d-request-summarized
for (const name of ["d-request", "d-request-summarized"]) {
  const r = read(name);
  const dir = `${root}/${name}`;
  const sent = (n) => (fs.existsSync(`${dir}/sent-${n}.txt`) ? fs.readFileSync(`${dir}/sent-${n}.txt`, "utf8") : "");
  check(`${name}: the turn before answers`, answered(r, 1) === "ACK TURN-01", answered(r, 1));
  const reply = answered(r, 2);
  const named = r.log.map((l) => l.match(/the turn's request alone is about (\d+) tokens with the system prompt/)).filter(Boolean).map((m) => Number(m[1]));
  check(`${name}: a request over the window is answered with a note naming its size and what to do`, named.length > 0 && reply === TEXT.tooLarge(named.at(-1), 32768), `${reply} (logged ${JSON.stringify(named)})`);
  const turn2 = r.requests.filter((q) => q.turn === 2);
  const asked = turn2.filter((q) => q.kind === "turn");
  // Its summary fails in both rows (with summaries working, Pi's summary of the request itself is too long to write), so
  // nothing is compacted and Pi doesn't retry: one call, whole.
  check(`${name}: the request reaches the model whole`, asked.length === 1 && asked.every((q) => q.promptTokens > 60000), JSON.stringify(asked.map((q) => q.promptTokens)));
  const user = r.entries.find((e) => e.type === "message" && e.message?.role === "user" && JSON.stringify(e.message.content).includes("TURN-02"));
  const stored = user ? (Array.isArray(user.message.content) ? user.message.content.map((c) => c?.text ?? "").join("") : String(user.message.content)) : "";
  // Never replaced: one context edit only leaves it out of what later turns send.
  const edits = user ? r.entries.filter((e) => e.type === "context_edit" && e.targetId === user.id) : [];
  const edited = edits.length !== 1 || edits[0].replacement !== null;
  check(`${name}: the session keeps the request whole`, Boolean(user) && !edited && stored === sent(2).trim() && stored.length > 260000, user ? `edits ${JSON.stringify(edits.map((e) => e.replacement))}, stored ${stored.length} characters, sent ${sent(2).length}` : "no such user message");
  const summaries = turn2.filter((q) => q.kind !== "turn").length;
  check(`${name}: nothing is compacted for a message too long on its own, and nothing loops (no entry, at most two summary calls)`, r.compactions.length === 0 && summaries <= 2, `${r.compactions.length} compactions, ${summaries} summary calls`);
  const turn3 = r.requests.filter((q) => q.turn === 3 && q.kind === "turn");
  check(`${name}: the next turn is sent the turn before the message, not the message`, turn3.length > 0 && turn3.every((q) => Array.isArray(q.markers) && q.markers.includes("TURN-01") && !q.markers.includes("TURN-02")), JSON.stringify(turn3.map((q) => q.markers)));
  check(`${name}: the gateway logs the request over the window`, r.log.some((l) => l.includes("the turn's request alone is about") && l.includes("over the model's window of 32768")), "no such gateway log line");
  check(`${name}: the next turn answers its own request`, answered(r, 3) === "ACK TURN-03", answered(r, 3));
}
// too-large: a message too long on its own whose summary is refused too. Its turn says exactly the too-long
// note; nothing is compacted, so the history stays as it was: the next turn is sent the first turn (and not the message,
// which is left out of what later turns send) and answers with no set-aside sentence. Without the context edit that
// leaves the message out, auto_compact still never sends it again: Pi's threshold check before the next prompt runs the
// fallback, which sets both earlier turns aside (not even the newest fits). So in auto it is the first turn's check
// that fails, not the message's.
for (const name of ["too-large-sliding", "too-large-auto"]) {
  const r = read(name);
  const named = r.log.map((l) => l.match(/the turn's request alone is about (\d+) tokens with the system prompt/)).filter(Boolean).map((m) => Number(m[1]));
  exactly(name, [ack(1), named.length === 1 ? TEXT.tooLarge(named[0], 16384) : "(no size logged once)", ack(3)]);
  check(`${name}: the message and its summary were refused with Ollama's 400`, r.requests.some((q) => q.turn === 2 && q.kind === "turn" && q.finish === "error400") && r.requests.some((q) => q.turn === 2 && q.kind !== "turn" && q.finish === "error400"), JSON.stringify(r.requests.filter((q) => q.turn === 2).map((q) => [q.kind, q.finish])));
  check(`${name}: no compaction entry is written for the message too long on its own`, r.compactions.length === 0, `${r.compactions.length} compactions: ${JSON.stringify(r.compactions.map((c) => record(c).cause ?? record(c).path))}`);
  const turn3 = r.requests.filter((q) => q.turn === 3 && q.kind === "turn");
  check(`${name}: the next turn is still sent the turn before the message`, turn3.length > 0 && turn3.every((q) => Array.isArray(q.markers) && q.markers.includes("TURN-01") && q.markers.includes("TURN-03")), JSON.stringify(turn3.map((q) => q.markers)));
  check(`${name}: the next turn is not sent the message too long on its own`, turn3.length > 0 && turn3.every((q) => Array.isArray(q.markers) && !q.markers.includes("TURN-02")), JSON.stringify(turn3.map((q) => q.markers)));
  check(`${name}: the gateway logs that nothing was compacted for it`, r.log.some((l) => l.includes("the turn's request alone is about") && l.includes("over the model's window of 16384") && l.includes("nothing was compacted (the history stays as it was)")), "no such gateway log line");
}
// too-large-restart: the same message, with the gateway restarted after turns 2 and 3: the message stays out of what
// turns 3 and 4 send (the context edit is read back from the session file), and each answers its own request. Every
// snapshot (after each turn and at each restart) only appended to the one before (the structure checks below).
for (const name of ["too-large-restart-sliding", "too-large-restart-auto"]) {
  const r = read(name);
  const named = r.log.map((l) => l.match(/the turn's request alone is about (\d+) tokens with the system prompt/)).filter(Boolean).map((m) => Number(m[1]));
  exactly(name, [ack(1), named.length === 1 ? TEXT.tooLarge(named[0], 16384) : "(no size logged once)", ack(3), ack(4)]);
  const starts = r.log.filter((l) => l.includes("Gateway listening at")).length;
  const restarts = fs.readdirSync(`${root}/${name}`).filter((f) => /^restart-\d+$/.test(f)).sort();
  check(`${name}: the gateway was restarted after turns 2 and 3`, starts === 3 && JSON.stringify(restarts) === JSON.stringify(["restart-2", "restart-3"]), `${starts} starts, restart snapshots ${JSON.stringify(restarts)}`);
  for (const t of [3, 4]) {
    const sent = r.requests.filter((q) => q.turn === t && q.kind === "turn");
    check(`${name}: after a restart, turn ${t} is sent the first turn and not the message too long on its own`, sent.length > 0 && sent.every((q) => Array.isArray(q.markers) && q.markers.includes("TURN-01") && !q.markers.includes("TURN-02")), JSON.stringify(sent.map((q) => q.markers)));
  }
  check(`${name}: no compaction entry is written for the message too long on its own`, r.compactions.length === 0, `${r.compactions.length} compactions`);
}
// too-large-midrun: a message the gateway sizes as too long on its own, met at Pi's threshold between a
// tool call and the next call (auto_compact) with the summary failing: the request is never left out there, so the turn
// gets the too-long note exactly (never an earlier turn's answer), nothing is compacted, and the next turn is sent the
// first turn and answers its own. sliding_window never runs Pi's threshold compaction, so only overflow reaches it.
for (const name of ["too-large-midrun-auto", "too-large-midrun-sliding"]) {
  const r = read(name);
  const named = r.log.map((l) => l.match(/the turn's request alone is about (\d+) tokens with the system prompt/)).filter(Boolean).map((m) => Number(m[1]));
  exactly(name, [ack(1), named.length === 1 ? TEXT.tooLarge(named[0], 32768) : `(no size logged once: ${JSON.stringify(named)})`, ack(3)]);
  check(`${name}: no compaction entry is written for the message too long on its own`, r.compactions.length === 0, `${r.compactions.length} compactions: ${JSON.stringify(r.compactions.map((c) => record(c).cause ?? record(c).path))}`);
  const turn3 = r.requests.filter((q) => q.turn === 3 && q.kind === "turn");
  check(`${name}: the next turn is sent the first turn and not the message too long on its own`, turn3.length > 0 && turn3.every((q) => Array.isArray(q.markers) && q.markers.includes("TURN-01") && q.markers.includes("TURN-03") && !q.markers.includes("TURN-02")), JSON.stringify(turn3.map((q) => q.markers)));
}
// too-large-answered: a message the gateway sizes as too long on its own that the provider takes and answers:
// the answer stands; Pi's check before the next prompt sets both earlier turns aside (the fallback keeps nothing when
// not even the newest whole turn fits, never that answer without its question), and the next turn's sentence never says
// the answered message wasn't answered.
for (const name of ["too-large-answered-auto", "too-large-answered-sliding"]) {
  const r = read(name);
  exactly(name, [ack(1), ack(2), `To make room, the model no longer sees the 2 earliest turns of this conversation. They are still saved in the conversation. ${ack(3)}`, ack(4)]);
  const turn2 = r.requests.filter((q) => q.turn === 2 && q.kind === "turn");
  check(`${name}: the message too long on its own was sent and answered`, turn2.some((q) => q.finish === "stop"), JSON.stringify(turn2.map((q) => q.finish)));
  const turn3 = r.requests.filter((q) => q.turn === 3 && q.kind === "turn");
  check(`${name}: the next turn is never sent the answered turn's reply without its question`, turn3.length > 0 && turn3.every((q) => Array.isArray(q.markers) && q.markers.includes("TURN-03") && !q.markers.includes("TURN-02")), JSON.stringify(turn3.map((q) => q.markers)));
  const between = r.compactions.filter((c) => record(c).path === "fallback" && record(c).betweenTurns === true);
  check(`${name}: the fallback between turns keeps nothing when not even the newest whole turn fits`, between.length === 1 && record(between[0]).keptNothing === true && between[0].firstKeptEntryId === between[0].id, JSON.stringify(between.map((c) => ({ kept: c.firstKeptEntryId, id: c.id, keptNothing: record(c).keptNothing }))));
}
// d-band, loop: Pi always has a cut on a small window; every turn answers its own request.
for (const name of ["d-band-sliding", "d-band-auto"]) exactly(name, [ack(1), ack(2), ack(3)]);
for (const name of ["loop-sliding", "loop-auto"]) {
  const r = read(name);
  check(`${name}: the long tool loop answers its own request`, answered(r, 1) === "ACK TURN-01", answered(r, 1));
  check(`${name}: the turns after it answer their own`, answered(r, 2) === "ACK TURN-02" && answered(r, 3) === "ACK TURN-03", `${answered(r, 2)} / ${answered(r, 3)}`);
  check(`${name}: Pi compacts inside the loop`, r.compactions.length > 0, "no compaction written");
}
{
  const r = read("f-mute");
  check("f-mute: the turns around it answer their own", answered(r, 1) === "ACK TURN-01" && answered(r, 3) === "ACK TURN-03", `${answered(r, 1)} / ${answered(r, 3)}`);
  const sizes = noteSizes(r);
  check("f-mute: a turn that ends at the window with nothing written gets the note", sizes.length === 1 && answered(r, 2) === TEXT.noRoom(sizes[0]), `${answered(r, 2)} / ${JSON.stringify(sizes)}`);
  check("f-mute: the gateway logs the turn answered with the note", r.log.some((l) => l.includes("[mindstone] [compaction] the turn ended without an answer") && l.includes("its last request was about") && l.includes("of the model's window of 32768")), "no such gateway log line");
}
{
  const r = read("e-secret");
  const dir = `${root}/e-secret`;
  check("e-secret: every turn answers its own request", [1, 2, 3, 4].every((n) => answered(r, n).endsWith(`ACK TURN-0${n}`)), [1, 2, 3, 4].map((n) => answered(r, n).slice(-12)).join(" / "));
  check("e-secret: a failing summary is replaced by the fallback", r.compactions.some((c) => record(c).path === "fallback" && record(c).cause === "summary_failed"), JSON.stringify(r.compactions.map((c) => record(c).cause ?? record(c).path)));
  check("e-secret: the provider's error text never reaches the gateway log", r.log.length > 0 && !r.log.some((l) => l.includes("SECRET-MARKER-642")), "the marker is in the gateway log");
  const sessionText = fs.existsSync(`${dir}/sessions-copy`) ? fs.readdirSync(`${dir}/sessions-copy`).map((f) => fs.readFileSync(`${dir}/sessions-copy/${f}`, "utf8")).join("") : "";
  check("e-secret: the provider's error text never reaches the session", sessionText.length > 0 && !sessionText.includes("SECRET-MARKER-642"), "the marker is in the session file");
  check("e-secret: the log names the status, the code and the length only", r.log.some((l) => /the summary failed \(provider error, status 400, code invalid_request_error, \d+ characters\)/.test(l)), "no such gateway log line");
}
// The gateway's compaction after a window-full note (#642): on a 16,384-token model the agent's instructions and
// tools are about 11,000 of the provider's tokens, so a paste or a long loop can fill the window while Pi, which cuts
// by characters / 4, finds no cut. Each row's replies are what it should say, exactly; then its structure.
const windowFull = (r) => r.compactions.filter((c) => record(c).cause === "window_full");
// Each turn only appended to the session's files: every file a turn's snapshot has starts with the earlier snapshot's
// bytes (the gateway's compaction is appended as Pi's own are; nothing earlier is rewritten). A gateway restart's
// snapshot (restart-<turn>, taken with the gateway stopped) sits between that turn's and the next.
const appendOnly = (name) => {
  const dir = `${root}/${name}`;
  const at = (f) => Number(f.split("-")[1]) + (f.startsWith("restart-") ? 0.5 : 0);
  const snaps = fs.readdirSync(dir).filter((f) => /^(after|restart)-\d+$/.test(f)).sort((a, b) => at(a) - at(b));
  const files = (snap) => Object.fromEntries(fs.readdirSync(`${dir}/${snap}`).filter((f) => f.endsWith(".jsonl")).map((f) => [f, fs.readFileSync(`${dir}/${snap}/${f}`)]));
  const problems = [];
  for (let i = 1; i < snaps.length; i += 1) {
    const before = files(snaps[i - 1]), after = files(snaps[i]);
    for (const [file, bytes] of Object.entries(before)) {
      const later = after[file];
      if (!later || later.length < bytes.length || !later.subarray(0, bytes.length).equals(bytes)) problems.push(`${snaps[i]}/${file}`);
    }
  }
  return { snaps: snaps.filter((f) => f.startsWith("after-")).length, restarts: snaps.filter((f) => f.startsWith("restart-")).length, problems };
};
// The table: every window-full form, the full turn being turn 2. Summaries fail, so the gateway's fallback has already
// left turn 1 out: the paste turn's own request filled the window, so it is told to ask for less, and turn 3 that both
// turns were set aside (the fallback's too, not only the compaction after the note), its previous message
// because it needed more room. The size is a floor (at least about) when the failing
// call carried no count: the refusals, and the provider with no usage.
const FORMS = [["empty", false], ["one-token", false], ["one-nousage", true], ["llama400", true], ["ollama400", true], ["silent", false], ["reasoning-full", false]];
const TABLE = [...FORMS.flatMap(([form, floor]) => [[`full-${form}-sliding`, floor], [`full-${form}-auto`, floor]]), ["full-nousage-all-sliding", true], ["full-nousage-all-auto", true]];
for (const [name, floor] of TABLE) {
  exactly(name, [ack(1), TEXT.ownTurn, `${TEXT.twoOwnTurn} ${ack(3)}`, ack(4)]);
  const sizes = noteSizes(read(name));
  check(`${name}: the size logged for the note is ${floor ? "a floor (at least about)" : "the provider's count (about)"}`, sizes.length === 1 && sizes[0].floor === floor, JSON.stringify(sizes));
}
// A server refusing requests over 36,000 or 44,000 characters: o36's first turn of reads is refused, set aside and told to
// ask for less; the next, smaller ask is answered, with no repeat refusal and no second note. o44 answers throughout.
for (const name of ["o36-sliding", "o36-auto"]) {
  exactly(name, [TEXT.ownTurn, `${TEXT.oneOwnTurn} ${ack(2)}`, ack(3)]);
  const r = read(name);
  const refusedLater = r.requests.filter((q) => q.turn >= 2 && q.finish === "error400").length;
  check(`${name}: following the advice doesn't loop: no refusal and no note after the first`, refusedLater === 0 && noteSizes(r).length === 1 && noteSizes(r)[0].floor === true, `${refusedLater} refusals later, notes ${JSON.stringify(noteSizes(r))}`);
}
for (const name of ["o44-sliding", "o44-auto"]) exactly(name, [ack(1), ack(2), ack(3)]);
// The request stayed in view (the room is sized from calls after the latest compaction only): the note says to
// reply briefly, not to send it again, and the next turn's sentence carries no previous-message clause. These rows
// fill the window naturally, so which turn fills it can move by one with the length of the agent's instructions (they
// hold the folder's path): the full turn is the one whose reply is that note exactly, and every other turn is checked
// exactly too.
// Which turns each row may fill on (observed: w16-loop 2, nat-silent 1 or 2, cert 2, r16-many 9): a note on any
// other turn fails, and r16-many's eight turns of four reads must answer their own requests.
const IN_VIEW = [["w16-loop-sliding", 3, [1, 2]], ["w16-loop-auto", 3, [1, 2]], ["nat-silent-sliding", 3, [1, 2]], ["nat-silent-auto", 3, [1, 2]], ["cert-sliding", 4, [1, 2]], ["r16-many-sliding", 10, [9]], ["r16-many-auto", 10, [9]]];
// When Pi's own recovery summarized the full turn's request (in the session, the request comes before
// the latest compaction's first kept entry), it counts as set aside: the note says to send it again, and the next
// turn's sentence carries the previous-message clause. nat-silent-sliding does this when it fills on its first turn
// (its loop's own compaction summarized the request), as it does from the mutation check's folder.
const summarizedRequest = (r) => {
  const c = windowFull(r)[0];
  const at = c ? r.entries.indexOf(c) : -1;
  let prev = -1; for (let i = at - 1; i >= 0; i -= 1) if (r.entries[i].type === "compaction") { prev = i; break; }
  if (prev < 0) return false;
  const kept = r.entries.findIndex((e) => e.id === r.entries[prev].firstKeptEntryId);
  let newest = -1; for (let i = at - 1; i >= 0; i -= 1) if (r.entries[i].type === "message" && r.entries[i].message?.role === "user") { newest = i; break; }
  return newest >= 0 && kept > newest;
};
// The in-view evaluation, on a row's replies and logs: what each turn must say, and whether the note is on a turn the
// row may fill on.
const inView = (r, turns, at) => {
  const sizes = noteSizes(r);
  const summarized = summarizedRequest(r);
  const note = sizes.length === 1 ? (summarized ? TEXT.madeRoom(sizes[0]) : TEXT.madeRoomInView(sizes[0])) : undefined;
  const full = note ? r.replies.findIndex((x) => x.text === note) : -1;
  const want = Array.from({ length: turns }, (_, i) => ack(i + 1));
  if (full >= 0) {
    want[full] = note;
    if (full + 1 < turns) want[full + 1] = `${summarized ? TEXT.partOfOneSummarized : TEXT.partOfOne} ${ack(full + 2)}`;
  }
  const pinned = full >= 0 && full + 1 < turns && at.includes(full + 1);
  return { sizes, full, want, pinned, summarized };
};
for (const [name, turns, at] of IN_VIEW) {
  const r = read(name);
  const { sizes, full, want, pinned, summarized } = inView(r, turns, at);
  exactly(name, want);
  check(`${name}: one turn fills the window, on a turn it may, its request kept unless Pi summarized it, and no overhead note`, pinned && sizes[0].floor === false && windowFull(r).length === 1 && record(windowFull(r)[0]).windowFull?.lastRequestSetAside === summarized && overheadSizes(r).length === 0, `at ${full + 1}, allowed ${JSON.stringify(at)} / ${JSON.stringify(sizes)} / ${JSON.stringify(windowFull(r).map((c) => record(c).windowFull))}`);
}
for (const name of ["r16-many-sliding", "r16-many-auto"]) {
  const r = read(name);
  check(`${name}: every turn of four reads answers its own request`, [1, 2, 3, 4, 5, 6, 7, 8].every((n) => answered(r, n) === ack(n)), [1, 2, 3, 4, 5, 6, 7, 8].map((n) => answered(r, n).slice(0, 40)).join(" / "));
}
// Test the test: the same row's replies with its note moved to another turn (and the sentence after it) must fail.
{
  const r = read("r16-many-sliding");
  const sizes = noteSizes(r);
  if (sizes.length === 1) {
    const moved = { ...r, replies: r.replies.map((x) => ({ ...x, text: x.n === 4 ? TEXT.madeRoomInView(sizes[0]) : x.n === 5 ? `${TEXT.partOfOne} ${ack(5)}` : ack(x.n) })) };
    const result = inView(moved, 10, [9]);
    check("test the test: a note moved to a turn the row may not fill on fails", result.full === 3 && result.pinned === false, JSON.stringify({ full: result.full, pinned: result.pinned }));
  } else check("test the test: a note moved to a turn the row may not fill on fails", false, "r16-many-sliding has no note to move");
}
// The set-aside form on a full flow: the newest request set aside with earlier turns in view (not its own turn's work).
{
  const r = read("set-aside-sliding");
  const sizes = noteSizes(r);
  exactly("set-aside-sliding", [ack(1), ack(2), sizes.length === 1 ? TEXT.madeRoom(sizes[0]) : "(no note logged)", `To make room, the model no longer sees 3 turns of this conversation. They are still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer. ${ack(4)}`]);
  const w = windowFull(r).map((c) => record(c).windowFull);
  check("set-aside-sliding: the newest request was set aside, and not because its own work filled the window", w.length === 1 && w[0].lastRequestSetAside === true && w[0].ownTurnOnly === false && w[0].floor === false, JSON.stringify(w));
}
// Rows that never reach the window: every turn answers its own request.
for (const name of ["w16-paste-sliding", "w16-paste-auto", "w16-reserve-sliding", "w16-reserve-auto"]) {
  const r = read(name);
  exactly(name, r.replies.map((x) => ack(x.n)));
}
// The structure of every row above: one gateway compaction per note, tool calls kept with their results, the session
// file only appended to, and no provider text in the gateway log.
const NO_NOTE = ["o44-sliding", "o44-auto", "w16-paste-sliding", "w16-paste-auto", "w16-reserve-sliding", "w16-reserve-auto"];
const PROVIDER_WORDS = ["exceeds the available context size", "prompt too long", "exceeded max context length", "SECRET-MARKER-642"];
for (const name of [...TABLE.map(([n]) => n), "o36-sliding", "o36-auto", "o44-sliding", "o44-auto", ...IN_VIEW.map(([n]) => n), "set-aside-sliding", "too-large-sliding", "too-large-auto", "too-large-restart-sliding", "too-large-restart-auto", "too-large-midrun-auto", "too-large-midrun-sliding", "too-large-answered-auto", "too-large-answered-sliding", "w16-paste-sliding", "w16-paste-auto", "w16-reserve-sliding", "w16-reserve-auto", "reason-cut-auto"]) {
  const r = read(name);
  check(`${name}: one gateway compaction for each window-full note`, windowFull(r).length === noteSizes(r).length, `${windowFull(r).length} compactions, ${noteSizes(r).length} notes`);
  if (NO_NOTE.includes(name)) check(`${name}: a compaction entry is written (exactly one)`, r.compactions.length === 1, `${r.compactions.length} compactions`);
  const pairs = pairsBroken(r);
  check(`${name}: the gateway's compactions keep each tool call with its results`, pairs === "", pairs);
  const appended = appendOnly(name);
  check(`${name}: each turn only appended to the session file (its earlier bytes are unchanged)`, appended.snaps === r.replies.length && appended.problems.length === 0, `${appended.snaps} snapshots; rewritten: ${appended.problems.slice(0, 3).join(", ")}`);
  const leaked = PROVIDER_WORDS.filter((w) => r.log.some((l) => l.includes(w)));
  check(`${name}: no provider text reaches the gateway log`, leaked.length === 0, leaked.join(", "));
}
// No usage: the compaction's sizing comes from characters / 4 with the overhead, as at least the window, never 0.
for (const name of ["full-nousage-all-sliding", "full-nousage-all-auto"]) {
  const full = windowFull(read(name)).map((c) => record(c).windowFull);
  check(`${name}: with no provider count the gateway sizes from characters / 4, never from 0`, full.length === 1 && full[0].measured === false && full[0].floor === true && full[0].promptTokens >= 16384, JSON.stringify(full));
}
// Answers cut off at the output cap are kept, with usage and without.
const CUT = `ACK TURN-02 partial answer cut at the output cap ${"word ".repeat(400)}`.trim().replace(/\s+/g, " ").slice(0, 900);
for (const name of ["cut-nousage", "cut-usage"]) {
  exactly(name, [ack(1), CUT, ack(3)]);
  check(`${name}: no window-full note is logged`, noteSizes(read(name)).length === 0, "a note was logged");
}
// A reasoning model that spent its whole budget on reasoning with room in the window (#750): the turn is answered as a
// turn with no text, nothing is compacted or set aside, and no note is given. Turn 2's reply is the gateway's error
// body, compared by its parsed message (equality, never a pattern).
const NO_TEXT_LENGTH = "the model returned no text (stop reason: length)";
const errorMessage = (text) => { try { return JSON.parse(text)?.error?.message; } catch { return undefined; } };
for (const name of ["reason-short-sliding", "reason-short-auto", "reason-long-sliding", "reason-long-auto"]) {
  const r = read(name);
  const long = name.startsWith("reason-long");
  const got = r.replies.map((x) => x.text);
  const wrong = [];
  if (got.length !== 3) wrong.push(`${got.length} replies, not 3`);
  if (got[0] !== ack(1)) wrong.push(`turn 1: said ${JSON.stringify(got[0] ?? "(nothing)")}, not ${JSON.stringify(ack(1))}`);
  if (errorMessage(got[1] ?? "") !== NO_TEXT_LENGTH) wrong.push(`turn 2: said ${JSON.stringify(got[1] ?? "(nothing)")}, not an error whose message is ${JSON.stringify(NO_TEXT_LENGTH)}`);
  if (got[2] !== ack(3)) wrong.push(`turn 3: said ${JSON.stringify(got[2] ?? "(nothing)")}, not ${JSON.stringify(ack(3))}`);
  check(`${name}: every turn says exactly what it should`, wrong.length === 0, wrong.slice(0, 2).join(" / "));
  const lines = r.log.filter((l) => l.includes("[compaction] window_full") || l.includes("the turn's request alone is about"));
  check(`${name}: no window-full note, no compaction and no too-long note for the reasoning stop`, noteSizes(r).length === 0 && overheadSizes(r).length === 0 && r.compactions.length === 0 && lines.length === 0, `${noteSizes(r).length} notes, ${overheadSizes(r).length} overhead notes, ${r.compactions.length} compactions, ${lines.length} log lines`);
  // Test the test: the fixture is what it claims (a length stop whose whole 32,768-token budget was reasoning, with the
  // request and the output under the window less Pi's 4,096; the long rows over half the room).
  const stops = r.requests.filter((q) => q.turn === 2 && q.kind === "turn");
  check(`${name}: the reasoning stop had room to spare`, stops.length > 0 && stops.every((q) => q.finish === "length" && q.completion === 32768 && q.reasoning === 32768 && q.promptTokens + q.completion < 262144 - 4096 && (!long || q.promptTokens > 150000)), JSON.stringify(stops.map((q) => ({ finish: q.finish, promptTokens: q.promptTokens, completion: q.completion, reasoning: q.reasoning }))));
  if (long) {
    const last = r.requests.filter((q) => q.turn === 3 && q.kind === "turn").at(-1);
    check(`${name}: the next turn is still sent the earlier turns`, Boolean(last) && Array.isArray(last.markers) && last.markers.includes("TURN-01") && last.promptTokens > 150000, last ? JSON.stringify({ markers: last.markers, promptTokens: last.promptTokens }) : "no call for turn 3");
  }
}
// A reasoning stop at a budget Pi didn't cut, on a model whose session maxTokens (16,384 in sliding_window, a quarter of
// the window) is below its catalog's (32,768): read against the session's, the turn is a reply with no text (#755).
{
  const r = read("reason-short-w64-sliding");
  const got = r.replies.map((x) => x.text);
  const wrong = [];
  if (got.length !== 3) wrong.push(`${got.length} replies, not 3`);
  if (got[0] !== ack(1)) wrong.push(`turn 1: said ${JSON.stringify(got[0] ?? "(nothing)")}, not ${JSON.stringify(ack(1))}`);
  if (errorMessage(got[1] ?? "") !== NO_TEXT_LENGTH) wrong.push(`turn 2: said ${JSON.stringify(got[1] ?? "(nothing)")}, not an error whose message is ${JSON.stringify(NO_TEXT_LENGTH)}`);
  if (got[2] !== ack(3)) wrong.push(`turn 3: said ${JSON.stringify(got[2] ?? "(nothing)")}, not ${JSON.stringify(ack(3))}`);
  check("reason-short-w64-sliding: every turn says exactly what it should", wrong.length === 0, wrong.slice(0, 2).join(" / "));
  check("reason-short-w64-sliding: no window-full note and no compaction for the reasoning stop", noteSizes(r).length === 0 && r.compactions.length === 0, `${noteSizes(r).length} notes, ${r.compactions.length} compactions`);
  // Test the test: the budget sent was the session's 16,384 (uncut, below the catalog's 32,768), all of it reasoning,
  // under the line.
  const stops = r.requests.filter((q) => q.turn === 2 && q.kind === "turn");
  check("reason-short-w64-sliding: the reasoning stop spent the session's whole budget, uncut, with room to spare", stops.length > 0 && stops.every((q) => q.finish === "length" && q.budget === 16384 && q.completion === 16384 && q.reasoning === 16384 && q.promptTokens + q.completion < 65536 - 4096), JSON.stringify(stops.map((q) => ({ finish: q.finish, promptTokens: q.promptTokens, budget: q.budget, completion: q.completion, reasoning: q.reasoning }))));
}
// A reasoning stop that spent a budget Pi cut, with the request and the reply below the line by the provider's count
// (#755): a paste the provider counts at about characters / 5, which Pi estimates at characters / 4. Summaries fail, so
// Pi's compact-and-retry keeps the request and its retry is cut again. The turn is window-full: the note, the gateway's
// compaction after it, and the next turn's sentence, never "the model returned no text".
{
  const name = "reason-cut-auto";
  const r = read(name);
  exactly(name, [ack(1), TEXT.ownTurn, `${TEXT.twoOwnTurn} ${ack(3)}`]);
  const sizes = noteSizes(r);
  const w = windowFull(r).map((c) => record(c).windowFull);
  check(`${name}: one note sized by the provider's count, and the gateway's compaction says the turn's own request filled the window`, sizes.length === 1 && sizes[0].floor === false && sizes[0].window === 65536 && w.length === 1 && w[0]?.ownTurnOnly === true && w[0]?.floor === false, JSON.stringify({ sizes, w }));
  // Test the test: turn 2 made two calls (its own and Pi's retry), each stopped at a budget Pi cut (below 32,768),
  // spent all of it on reasoning, and stayed under the line (65,536 less 4,096) by the provider's count, so only the
  // cut makes it full.
  const stops = r.requests.filter((q) => q.turn === 2 && q.kind === "turn");
  check(`${name}: the call and Pi's retry each stopped at a budget Pi cut, below the line by the provider's count`, stops.length === 2 && stops.every((q) => q.finish === "length" && q.budget > 1 && q.budget < 32768 && q.completion === q.budget && q.reasoning === q.completion && q.promptTokens + q.completion < 65536 - 4096), JSON.stringify(stops.map((q) => ({ finish: q.finish, promptTokens: q.promptTokens, budget: q.budget, completion: q.completion, reasoning: q.reasoning }))));
}
// The control: a reasoning stop at a full window is still window-full, by the new rules, not the 1-token one. Pi cut
// that call's budget, so it is full by the cut as well as by the line; full-reasoning-line-* below show the line alone.
for (const name of ["full-reasoning-full-sliding", "full-reasoning-full-auto"]) {
  const last = read(name).requests.filter((q) => q.turn === 2 && q.kind === "turn").at(-1);
  check(`${name}: the full turn's last call wrote more than 1 token, all reasoning`, Boolean(last) && last.completion > 1 && last.reasoning === last.completion, last ? JSON.stringify({ promptTokens: last.promptTokens, completion: last.completion, reasoning: last.reasoning }) : "no call for turn 2");
}
// The line on its own (#750): turn 2 is window-full only because its request with the reply reached the window less
// Pi's 4,096 (Pi didn't cut the budget). The note says to send it again, turn 3 opens with the sentence for both turns
// and its previous-message clause, and turn 4 answers.
for (const name of ["full-reasoning-line-sliding", "full-reasoning-line-auto"]) {
  const r = read(name);
  const sizes = noteSizes(r);
  exactly(name, [ack(1), sizes.length === 1 ? TEXT.madeRoom(sizes[0]) : "(no note logged)", `To make room, the model no longer sees 2 turns of this conversation. They are still saved in the conversation. Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer. ${ack(3)}`, ack(4)]);
  // Test the test: turn 2 made one call, stopped at the budget it asked for (512, the model's maxTokens: not cut),
  // spent all of it on reasoning, and the request with the reply reached 16,384 less 4,096 but not 16,384 by the
  // provider's count, so neither the cut nor a line without Pi's 4,096 makes it full.
  const stops = r.requests.filter((q) => q.turn === 2 && q.kind === "turn");
  check(`${name}: the full turn's one call stopped at a budget Pi didn't cut, at the line with Pi's 4,096 and under the window`, stops.length === 1 && stops.every((q) => q.finish === "length" && q.budget === 512 && q.completion === q.budget && q.reasoning === q.completion && q.promptTokens + q.completion >= 16384 - 4096 && q.promptTokens + q.completion < 16384), JSON.stringify(stops.map((q) => ({ finish: q.finish, promptTokens: q.promptTokens, budget: q.budget, completion: q.completion, reasoning: q.reasoning }))));
}
// A model smaller than the agent's instructions and tools (with Pi's 4,096): each turn says so once,
// and nothing is compacted or retried for it.
for (const [name, window] of [["w8-sliding", 8192], ["w8-auto", 8192], ["w4-sliding", 4096], ["w4-auto", 4096]]) {
  const r = read(name);
  const o = overheadSizes(r);
  exactly(name, [0, 1, 2].map((i) => TEXT.overhead(o[i], window)));
  check(`${name}: nothing is compacted for it, and nothing loops`, windowFull(r).length === 0 && [1, 2, 3].every((n) => r.requests.filter((q) => q.turn === n && q.kind === "turn").length <= 2), `${windowFull(r).length} gateway compactions; requests ${JSON.stringify([1, 2, 3].map((n) => r.requests.filter((q) => q.turn === n && q.kind === "turn").length))}`);
}
// Condition 4: a message alone over the window keeps its own note, and the gateway compacts nothing after it.
for (const name of ["d-request", "d-request-summarized"]) {
  const r = read(name);
  check(`${name}: the gateway compacts nothing after a message too big on its own`, windowFull(r).length === 0 && !r.log.some((l) => l.includes("window_full: the gateway compacted")), `${windowFull(r).length} gateway compactions`);
}
// e-secret: summaries fail through every tool loop, so each turn after one opens with what its fallbacks set aside, all
// of them together: part of turn 1; then turn 1 and part of turn 2; then turn 2 and part of turn 3. Its fifth
// turn (the newest request, a 40,000-character paste, alone in the window) is told to ask for less and set aside with
// the two turns before it; turn 6 opens with the sentence and the previous-message clause, then answers.
exactly("e-secret", [ack(1), `${TEXT.partOfOne} ${ack(2)}`, `${TEXT.twoOnePart} ${ack(3)}`, `${TEXT.twoOnePart} ${ack(4)}`, TEXT.ownTurn, `${TEXT.threeOwnTurn} ${ack(6)}`]);
// #737: a provider's refusal of a turn (not a window-full one) echoing the request: the route line names the failure
// by its status, code and length, and the provider's words reach neither stdout nor stderr (the gateway log).
{
  const r = read("route-secret");
  check("route-secret: the refused turn's route line carries no provider text", r.log.some((l) => /\[mindstone\] \[route\] run \S+ failed \([^)]+\): provider error, status 400, code invalid_request_error, \d+ characters$/.test(l)) && !r.log.some((l) => l.includes("SECRET-MARKER-642")), r.log.filter((l) => l.includes("[route]")).join(" | ").slice(0, 300));
  check("route-secret: the turns around it answer their own", answered(r, 1) === "ACK TURN-01" && answered(r, 3) === "ACK TURN-03", `${answered(r, 1)} / ${answered(r, 3)}`);
}
// The self-check: no check in this file may match a user-visible text by a pattern. It fails on a regular
// expression whose text starts like a note or a sentence (a "/" or "|" just before it, or inside new RegExp).
{
  const starts = ["To make" + " room", "This conver" + "sation", "This req" + "uest needs", "This mo" + "del's window", "This mes" + "sage alone", "Older mes" + "sages", "Your prev" + "ious message", "Your mes" + "sage is still"];
  const lines = fs.readFileSync(process.env.CONTEXT_FILL_SMOKE, "utf8").split("\n");
  const offenders = [];
  lines.forEach((line, index) => {
    for (const start of starts) {
      let at = line.indexOf(start);
      while (at >= 0) {
        const before = line.slice(0, at);
        if (/[/|]\^?(\\s[*+?])?\(?(\?:)?(\\s[*+?])?$/.test(before) || /new RegExp\(/.test(before)) offenders.push(`line ${index + 1}`);
        at = line.indexOf(start, at + 1);
      }
    }
  });
  check("self-check: no pattern over a note or a sentence in this smoke", offenders.length === 0, offenders.slice(0, 5).join(", "));
}
for (const name of ["a", "b", "c-obey-40000", "c-obey-16384", "c-ignore-short", "c-ignore-over", "c-lopsided", "d-request", "d-request-summarized", "d-band-sliding", "d-band-auto", "loop-sliding", "loop-auto", "f-mute", "e-secret", ...TABLE.map(([n]) => n), "o36-sliding", "o36-auto", "o44-sliding", "o44-auto", ...IN_VIEW.map(([n]) => n), "set-aside-sliding", "too-large-sliding", "too-large-auto", "too-large-restart-sliding", "too-large-restart-auto", "too-large-midrun-auto", "too-large-midrun-sliding", "too-large-answered-auto", "too-large-answered-sliding", "w16-paste-sliding", "w16-paste-auto", "w16-reserve-sliding", "w16-reserve-auto", "w8-sliding", "w8-auto", "w4-sliding", "w4-auto", "cut-usage", "cut-nousage", "route-secret", "reason-short-sliding", "reason-short-auto", "reason-long-sliding", "reason-long-auto", "reason-short-w64-sliding", "reason-cut-auto"]) announcedRight(name);
for (const line of fs.readFileSync(`${root}/unit.txt`, "utf8").split("\n").filter(Boolean)) {
  if (line.startsWith("ok unit: ")) console.log(line);
  else if (line.startsWith("FAIL unit: ")) { failed += 1; console.log(line); }
  else { failed += 1; console.log(`FAIL unit: the unit checks didn't run cleanly: ${line.slice(0, 200)}`); }
}
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
console.log("Context fill smoke test passed.");
NODE
