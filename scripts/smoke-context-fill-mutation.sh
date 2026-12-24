#!/usr/bin/env bash
# Mutation check for the context-fill guarantees (#642): each guarantee is undone in a copy of the tree, the copy is
# built, and scripts/smoke-context-fill.sh must fail on every check named for that mutant. A mutant that leaves the
# smoke green, fails it only some other way, stops it early, or doesn't parse or build fails this check (a crash or a
# build failure is never a kill). Every mutant is parse-swept first (TypeScript, syntax only). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. A mutant whose checks start
# "chat-stream: " is run against scripts/smoke-chat-stream.sh instead, which stops at its first failure: it is killed
# when that failure is the line named, exactly. Binds the smokes' ports (base+170 to base+305, base+47 and base+48).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-context-fill-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Context fill mutation check (#642) =="

rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-context-fill.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Context fill smoke test passed.$" "${WORK}/smoke.log"
}
run_chat_stream() {
  (cd "${WORK}/tree" && ./scripts/smoke-chat-stream.sh >"${WORK}/chat-stream.log" 2>&1) || return 1
  grep -q "^PASS: " "${WORK}/chat-stream.log"
}

# name | file | text to find (exactly once; \n is a line break) | replacement | the checks that must all fail (the
# start of each name, separated by ";"). No field may hold a "|" (the separator): write a mutant's logic without "||".
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the no-model fallback is removed|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|        return written;|        return written && undefined;|b: the turn that overflows with summaries failing answers its own request;c-ignore-over: the length check sends an over-budget summary to the fallback
the fallback drops the previous summary|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const summary = previous ? |  const summary = previous && false ? |b: the fallback's compaction keeps the previous summary
a failed summary is not logged|packages/mindstone-gateway/src/pi-session-executor.ts|    lines.push(`[mindstone] [compaction] ${reason}: ${what};|    if (record.cause !== "summary_failed") lines.push(`[mindstone] [compaction] ${reason}: ${what};|b: the gateway logs the failed summary and the fallback
the summary is not kept under its budget|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|const condensed = historyCall && previous.history.length > 0 && previousTokens.tokens > budgets.history / 2;|const condensed = historyCall && previous.history.length < 0 && previousTokens.tokens > budgets.history / 2;|c-obey-40000: every compaction is the model's;c-obey-16384: every compaction is the model's
the length check accepts an over-budget summary|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (overBudget) return "over_budget";|  if (overBudget && false) return "over_budget";|c-ignore-over: the length check sends an over-budget summary to the fallback
the fallback leaves out the turn's own request|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    firstKeptEntryId: branch[keepFrom]!.id as string,|    firstKeptEntryId: (preparation.firstKeptEntryId ?? branch[keepFrom]!.id) as string,|b: the turn that overflows with summaries failing answers its own request;b: the fallback keeps the turn's request whole
the fallback truncates the turn's own request|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    if (unit.request) continue;|    if (unit.request && used <= room) continue;|full-empty-sliding: every turn says exactly what it should
the fallback leaves out a tool call but keeps its result|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const omittedIds = cut ? cut.omitted.flatMap((unit) => unit.ids) : [];|  const omittedIds = cut ? cut.omitted.flatMap((unit) => unit.ids.slice(0, 1)) : [];|b: the fallback leaves out each tool call with all its results, and keeps them together
the keep-recent room isn't bounded by the window|packages/mindstone-gateway/src/pi-session-executor.ts|Math.min(wantedKeepRecentTokens, keepRecentBound)|wantedKeepRecentTokens|unit: the keep-recent room is bounded to half the window's threshold;unit: a per-model reserve sets the bound
a mute turn ends without the note|packages/mindstone-gateway/src/pi-session-executor.ts|        } else if (windowFull) {|        } else if (windowFull && Number.isNaN(0)) {|f-mute: a turn that ends at the window with nothing written gets the note
the file lists aren't carried|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  add(preparation.fileOps.read, previous.details?.readFiles);|  add(preparation.fileOps.read, []);|c-obey-40000: each compaction carries the earlier one's file lists
the provider's error text reaches the log|packages/mindstone-gateway/src/pi-session-executor.ts|  const known = PI_COMPACTION_FAILURES.find(([phrase]) => text.includes(phrase));|  if (text) return text;\n  const known = PI_COMPACTION_FAILURES.find(([phrase]) => text.includes(phrase));|e-secret: the provider's error text never reaches the gateway log
the gateway doesn't compact after the window-full note|packages/mindstone-gateway/src/pi-session-executor.ts|          if (outcome && "compaction" in outcome) {|          if (outcome && "compaction" in outcome && Number.isNaN(0)) {|w16-loop-sliding: every turn says exactly what it should;w16-loop-auto: every turn says exactly what it should
the set-aside sentence is missing|packages/mindstone-gateway/src/pi-session-executor.ts|        if (setAside !== undefined && text.trim()) text = |        if (setAside !== undefined && text.trim() && Number.isNaN(0)) text = |w16-loop-sliding: every turn says exactly what it should
the gateway compaction rewrites the session file|packages/mindstone-gateway/src/pi-session-executor.ts|              manager.appendCompaction?.(summary, firstKeptEntryId, tokensBefore, details, true);|              manager.appendCompaction?.(summary, firstKeptEntryId, tokensBefore, details, true);\n              writeFileSync(sessionFile, readFileSync(sessionFile, "utf8").replace("{", "{ "));|w16-loop-sliding: each turn only appended to the session file (its earlier bytes are unchanged)
a second note compacts again|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (previousRecord?.cause === "window_full" && !userSince) return|  if (false && previousRecord?.cause === "window_full" && !userSince) return|unit: a second note with no new user turn doesn't compact again
the over-window check leaves out the tools and the summary|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const tokens = Math.ceil((request + overhead.system + overhead.tools + overhead.summary) * ratio);|  const tokens = Math.ceil((request + overhead.system) * ratio);|unit: a request over the window only with its tools and the summary is named too large
the edited files aren't carried|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  add(preparation.fileOps.edited, previous.details?.modifiedFiles);|  add(preparation.fileOps.edited, []);|unit: a compaction carries the earlier one's modified files
the predicate ignores Pi's classifier|packages/mindstone-gateway/src/pi-session-executor.ts|  if (isContextOverflow && output.written === 0) {|  if (isContextOverflow && output.written === 0 && Number.isNaN(0)) {|full-llama400-sliding: every turn says exactly what it should;full-ollama400-auto: every turn says exactly what it should;unit: window-full rule: llama.cpp's 400
the predicate ignores the usage clause|packages/mindstone-gateway/src/pi-session-executor.ts|  if (reported) {|  if (reported && Number.isNaN(0)) {|full-one-token-sliding: every turn says exactly what it should;unit: window-full rule: a length stop with 1 token written ('Certainly', usage)
the predicate ignores tool calls|packages/mindstone-gateway/src/pi-session-executor.ts|  if (output.calledTool) return undefined;|  if (output.calledTool && Number.isNaN(0)) return undefined;|unit: window-full rule: a call that called a tool is not full
the predicate ignores the output count|packages/mindstone-gateway/src/pi-session-executor.ts|const reasoningOnly = Math.max(0, usage.output - usage.reasoning) <= 1;|const reasoningOnly = 0 <= 1;|unit: window-full rule: an answer cut at its cap with usage is not full
the length rule ignores how full the window was|packages/mindstone-gateway/src/pi-session-executor.ts|    const near = contextWindow > 0 && used >= contextWindow - PI_CONTEXT_SAFETY_TOKENS;|    const near = true;|reason-short-sliding: every turn says exactly what it should;reason-short-auto: every turn says exactly what it should;reason-long-sliding: every turn says exactly what it should;reason-long-sliding: the next turn is still sent the earlier turns;reason-long-auto: every turn says exactly what it should;reason-long-auto: the next turn is still sent the earlier turns;unit: window-full rule: reasoning that spent its budget with room to spare is not full
the length rule needs a full window for a one-token stop|packages/mindstone-gateway/src/pi-session-executor.ts|    if (usage.output <= 1) return "length_usage";|    if (usage.output <= 1 && Number.isNaN(0)) return "length_usage";|f-mute: a turn that ends at the window with nothing written gets the note;set-aside-sliding: every turn says exactly what it should;unit: window-full rule: a one-token stop with room to spare is still full
the fullness count leaves out cached tokens|packages/mindstone-gateway/src/pi-session-executor.ts|    const used = usage.input + usage.cacheRead + usage.cacheWrite + usage.output;|    const used = usage.input + usage.cacheWrite + usage.output;|unit: window-full rule: cached tokens count toward the window
the fullness count leaves out cache writes|packages/mindstone-gateway/src/pi-session-executor.ts|    const used = usage.input + usage.cacheRead + usage.cacheWrite + usage.output;|    const used = usage.input + usage.cacheRead + usage.output;|unit: window-full rule: cache writes count toward the window
the fullness count leaves out the output|packages/mindstone-gateway/src/pi-session-executor.ts|    const used = usage.input + usage.cacheRead + usage.cacheWrite + usage.output;|    const used = usage.input + usage.cacheRead + usage.cacheWrite;|unit: window-full rule: the output counts toward the window
the fullness line leaves out Pi's 4,096|packages/mindstone-gateway/src/pi-session-executor.ts|used >= contextWindow - PI_CONTEXT_SAFETY_TOKENS;|used >= contextWindow;|full-reasoning-full-sliding: every turn says exactly what it should;full-reasoning-full-auto: every turn says exactly what it should;unit: window-full rule: reasoning that reached the window less Pi's 4,096 is full
the fullness line is one token too high|packages/mindstone-gateway/src/pi-session-executor.ts|used >= contextWindow - PI_CONTEXT_SAFETY_TOKENS;|used > contextWindow - PI_CONTEXT_SAFETY_TOKENS;|unit: window-full rule: reasoning that reached the window less Pi's 4,096 is full
a reasoning stop with no known window counts as full|packages/mindstone-gateway/src/pi-session-executor.ts|const near = contextWindow > 0 && used >= |const near = used >= |unit: window-full rule: a reasoning stop on a model with no known window is not full
the predicate counts thinking as nothing written|packages/mindstone-gateway/src/pi-session-executor.ts|    else if (part?.type === "thinking" && typeof part.thinking === "string") written += part.thinking.trim().length;|    else if (part?.type === "thinking" && Number.isNaN(0)) written += 0;|unit: window-full rule: a length stop with no usage that wrote thinking is not full
the reply takes an earlier turn's answer|packages/mindstone-gateway/src/pi-session-executor.ts|  const assistant = list.slice(start).reverse()|  const assistant = list.slice(0).reverse()|unit: the reply is never an earlier turn's answer
the route line logs the provider's text|packages/mindstone-gateway/src/index.ts|(${provider.id}/${model.id}): ${logged}|(${provider.id}/${model.id}): ${text}|route-secret: the refused turn's route line carries no provider text
the set-aside sentence always says earliest|packages/mindstone-gateway/src/pi-session-executor.ts|    what = setAside.earliest ? |    what = true ? |unit: set-aside sentence after earlier summarized turns: never 'earliest';e-secret: every turn says exactly what it should
the set-aside sentence drops the last-message clause|packages/mindstone-gateway/src/pi-session-executor.ts|  if (!setAside.lastRequestSetAside) return "";|  if (Number.isNaN(NaN)) return "";|unit: set-aside sentence, the newest request among them, 1 turn;unit: set-aside sentence, the newest request among them, 2 turns;e-secret: every turn says exactly what it should
the edit tool's files aren't carried|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|const PI_CHANGING_TOOLS = ["write", "edit"];|const PI_CHANGING_TOOLS = ["write"];|unit: the gateway's compaction carries the earlier file lists and adds the ones it set aside (read, write and edit)
what a context edit left out is counted as set aside|packages/mindstone-gateway/src/pi-context-pruning-extension.ts| && entry.message?.role !== "system" && !(entry.id && omittedByEdit.has(entry.id));| && entry.message?.role !== "system";|unit: a message a context edit already left out isn't counted as set aside
the overhead check leaves out Pi's 4,096|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|overheadTokens + PI_CONTEXT_SAFETY_TOKENS >= window) return { skipped: "overhead_over_window"|overheadTokens >= window) return { skipped: "overhead_over_window"|unit: instructions and tools with Pi's 4,096 over the window: no compaction, and the note says to choose a larger window
the keep-recent bound leaves out Pi's 4,096|packages/mindstone-gateway/src/pi-session-executor.ts|input.overheadTokens + PI_CONTEXT_SAFETY_TOKENS);|input.overheadTokens);|r16-many-sliding: every turn says exactly what it should;unit: once the session exists, the keep-recent room is bounded with its overhead and Pi's 4,096
the clause appears when only tool results were cut|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const lastRequestSetAside = setAside.some(({ index }) => index === newestRequest);|  const lastRequestSetAside = partialTurn ? true : setAside.some(({ index }) => index === newestRequest);|unit: set-aside sentence, part of 1 turn, the newest request still in view: no previous-message clause;unit: set-aside sentence, 2 turns one of them in part, the newest request still in view
the window-full sizing counts calls before the latest compaction|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|index > latest && index >= keptStart && ratios.length < 20|index >= keptStart && ratios.length < 20|cert-sliding: every turn says exactly what it should;cert-sliding: one turn fills the window, on a turn it may
the classifier runs when something was written|packages/mindstone-gateway/src/pi-session-executor.ts|  if (isContextOverflow && output.written === 0) {|  if (isContextOverflow) {|unit: window-full rule: a stop over the window that wrote a real answer is not full (the classifier isn't asked);unit: window-full rule: an overflow refusal after partial text is not full (the classifier isn't asked)
the own_turn note is never chosen|packages/mindstone-gateway/src/pi-session-executor.ts|note = details.mindstone.windowFull?.ownTurnOnly ? "own_turn" : "made_room";|note = "made_room";|full-llama400-sliding: every turn says exactly what it should;o36-sliding: every turn says exactly what it should;e-secret: every turn says exactly what it should
a floor is said as a plain count|packages/mindstone-gateway/src/pi-session-executor.ts|  const about = floor ? "at least about" : "about";|  const about = "about";|unit: note text, exactly: made_room, request set aside, a floor;unit: note text, exactly: no_room, a floor
the turn's note never takes a floor|packages/mindstone-gateway/src/pi-session-executor.ts|          const floor = promptCount === 0;|          const floor = false;|full-llama400-sliding: the size logged for the note is a floor (at least about);o36-sliding: following the advice doesn't loop: no refusal and no note after the first
the made_room advice ignores a request still in view|packages/mindstone-gateway/src/pi-session-executor.ts|piMadeRoomAdvice(size.requestSetAside !== false)|piMadeRoomAdvice(true)|cert-sliding: every turn says exactly what it should;unit: note text, exactly: made_room, request still in view, a count
the own-turn clause says send it again|packages/mindstone-gateway/src/pi-session-executor.ts|  return setAside.ownTurnOnly|  return false && setAside.ownTurnOnly|full-llama400-sliding: every turn says exactly what it should;unit: note text, exactly: the sentence after an own_turn set-aside
the note leaves out the 4,096 kept for its answer|packages/mindstone-gateway/src/pi-session-executor.ts| tokens in all, including about ${PI_CONTEXT_SAFETY_TOKENS.toLocaleString("en-US")} kept for its answer`;| tokens in all`;|f-mute: a turn that ends at the window with nothing written gets the note;unit: note text, exactly: made_room, request set aside, a count
the made_room advice never says to send it again|packages/mindstone-gateway/src/pi-session-executor.ts|piMadeRoomAdvice(size.requestSetAside !== false)|piMadeRoomAdvice(false)|set-aside-sliding: every turn says exactly what it should;unit: note text, exactly: made_room, request set aside, a count
the overhead note says a literal 4,096|packages/mindstone-gateway/src/pi-session-executor.ts|which leaves less than the ${reserve.toLocaleString("en-US")} it keeps for its answer|which leaves less than the 4,096 it keeps for its answer|unit: note text, exactly: the instructions-and-tools note says the reserve the verdict subtracted (2,048 here), not a fixed 4,096
the fallback leaves out history when the request is too large on its own|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|        if (tooLarge) {|        if (tooLarge && Number.isNaN(0)) {|too-large-sliding: no compaction entry is written for the message too long on its own;too-large-auto: no compaction entry is written for the message too long on its own;unit: a request too large on its own, its summary failing
a fallback compaction that left messages out gives no set-aside sentence|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  return entry?.type === "compaction" && record?.path === "fallback" && (record.leftOut?.messages ?? 0) > 0;|  return entry?.type === "compaction" && record?.cause === "window_full" && (record.leftOut?.messages ?? 0) > 0;|b: the turn after the fallback opens with the set-aside sentence, exactly;c-ignore-over: every turn says exactly what it should
a request Pi summarized counts as still in view|packages/mindstone-gateway/src/pi-context-pruning-extension.ts| (newestRequest >= 0 && newestRequest < keptStart);| (newestRequest < 0 && newestRequest >= keptStart);|unit: a newest request Pi summarized counts as set aside (not still in view)
only the newest gateway compaction since the last turn is said|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  for (const at of compactions) {|  for (const at of compactions.slice(-1)) {|e-secret: every turn says exactly what it should;full-llama400-sliding: every turn says exactly what it should
a gateway compaction before the turn's request is not read|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const from = range?.from ?? newestUser + 1;|  const from = newestUser + 1;|unit: a gateway compaction written before the turn's request is read in its range
the too-large cancel leaves the request out on a threshold compaction|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|          if (event.reason === "overflow" && event.willRetry === true) {|          if (true) {|unit: a request too large on its own at the threshold (the run goes on);too-large-midrun-auto: every turn says exactly what it should
the too-large cancel leaves an answered turn out (overflow with no retry)|packages/mindstone-gateway/src/pi-context-pruning-extension.ts| && event.willRetry === true) {|) {|unit: a request too large on its own after an answered turn (overflow, no retry);too-large-answered-auto: every turn says exactly what it should;too-large-answered-sliding: every turn says exactly what it should
the context edit that keeps the too-large request out isn't written|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|            if (request.length > 0) runtime.omit?.(request);|            if (request.length > 0 && Number.isNaN(0)) runtime.omit?.(request);|unit: a request too large on its own, its summary failing;d-request: the session keeps the request whole;d-request: the next turn is sent the turn before the message, not the message;too-large-sliding: the next turn is not sent the message too long on its own;too-large-auto: the next turn is still sent the turn before the message;too-large-restart-sliding: after a restart, turn 3 is sent the first turn and not the message;too-large-restart-auto: after a restart, turn 3 is sent the first turn and not the message
the too-large check leaves out the fallback's note line|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|summary: fallbackSummaryTokens(preparation.previousSummary) }, live);|summary: Math.ceil((preparation.previousSummary?.length ?? 0) / 4) }, live);|unit: a request over the window only with the fallback's note line gets the too-long note
the reply's sentence leaves out the compactions from the end of the previous turn|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  return gatewaySetAside(branch, { from: priorUser + 1, to: requestAt > end ? requestAt : end });|  return gatewaySetAside(branch, { from: end, to: requestAt > end ? requestAt : end });|unit: one reply opens with one sentence
an answered request counts as not answered in the clause|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const requestOut = newestRequest >= 0 && gone.has(newestRequest) && !answered;|  const requestOut = newestRequest >= 0 && gone.has(newestRequest);|unit: set-aside sentence: an answered request set aside gets no previous-message clause;too-large-answered-auto: every turn says exactly what it should;too-large-answered-sliding: every turn says exactly what it should
the answered look-ahead stops at the first compaction|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|branch.slice(newestRequest + 1, answerEnd).some(answeredEntry);|branch.slice(newestRequest + 1, first).some(answeredEntry);|unit: set-aside sentence: a request answered after a compaction written during its turn gets no previous-message clause
the fallback keeps an answer without its question|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|firstKeptEntryId: keepFrom === undefined ? null : (branch[keepFrom]!.id as string), omitted: [],|firstKeptEntryId: keepFrom === undefined ? (branch.at(-1)!.id as string) : (branch[keepFrom]!.id as string), omitted: [],|unit: between turns, when not even the newest whole turn fits, the fallback keeps nothing, never its answer without its question;too-large-answered-auto: the next turn is never sent the answered turn's reply without its question;too-large-answered-sliding: the next turn is never sent the answered turn's reply without its question
the summary's compaction keeps an answer without its question|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|firstKeptEntryId = keepFrom === undefined ? null : branch[keepFrom]?.id ?? firstKeptEntryId;|firstKeptEntryId = keepFrom === undefined ? branch.at(-1)?.id : branch[keepFrom]?.id ?? firstKeptEntryId;|unit: between turns, when what Pi keeps is over the window and not even the newest whole turn fits, the summary's compaction keeps nothing
the no-text phrase is masked in the route log|packages/mindstone-gateway/src/pi-session-executor.ts| return PI_SESSION_NO_TEXT_DETAIL;| return ["provider error", `${text.length} characters`].join(", ");|chat-stream: the gateway log does not have a line ending in the no-text phrase for each of the 13 turns whose model returned no text
the route log carries the stop reason|packages/mindstone-gateway/src/pi-session-executor.ts| return PI_SESSION_NO_TEXT_DETAIL;| return text;|chat-stream: the gateway log does not have a line ending in the no-text phrase for each of the 13 turns whose model returned no text
the cut rule ignores whether Pi cut the budget|packages/mindstone-gateway/src/pi-session-executor.ts|budget.asked > 0 && budget.sent < budget.asked && |budget.asked > 0 && |unit: window-full rule: reasoning that spent a budget Pi didn't cut is not full;unit: window-full rule: a sent limit above the asked one is not a cut;reason-short-sliding: every turn says exactly what it should;reason-short-auto: every turn says exactly what it should;reason-long-sliding: every turn says exactly what it should;reason-long-auto: every turn says exactly what it should;reason-short-w64-sliding: every turn says exactly what it should
the cut rule ignores whether the reply reached the budget|packages/mindstone-gateway/src/pi-session-executor.ts|usage.output >= budget.sent;|true;|unit: window-full rule: reasoning 1 token short of a cut budget is not full
the cut rule needs the reply to pass the budget|packages/mindstone-gateway/src/pi-session-executor.ts|usage.output >= budget.sent;|usage.output > budget.sent;|unit: window-full rule: reasoning that spent a budget Pi cut, room to spare by the provider's count, is full;unit: window-full rule: OpenAI Responses' smallest budget of 16, all reasoning, is full;reason-cut-auto: every turn says exactly what it should
the cut rule ignores text|packages/mindstone-gateway/src/pi-session-executor.ts|return reasoningOnly && (|return (cut ? true : reasoningOnly) && (|unit: window-full rule: a cut budget with 2 tokens of text is not full
no output limit is read from a request|packages/mindstone-gateway/src/pi-session-executor.ts|  const request = payload as Record<string, unknown>;|  if (Number.isFinite(0)) return undefined;\n  const request = payload as Record<string, unknown>;|reason-cut-auto: every turn says exactly what it should;unit: sent output limit: OpenAI-compatible completions (max_completion_tokens);unit: sent output limit: the one in force at the message's end is kept when a later request is sent
the Responses output limit is not read|packages/mindstone-gateway/src/pi-session-executor.ts|  return limit(request.max_output_tokens)\n    ?? limit(request.max_completion_tokens)|  return limit(request.max_completion_tokens)|unit: sent output limit: OpenAI and Azure OpenAI Responses (max_output_tokens)
the Google output limit is not read|packages/mindstone-gateway/src/pi-session-executor.ts|    ?? limit(field(request.config, "maxOutputTokens"))\n    ?? limit(field(request.inferenceConfig, "maxTokens"))|    ?? limit(field(request.inferenceConfig, "maxTokens"))|unit: sent output limit: Google and Vertex (config.maxOutputTokens)
the newest request's limit is read, not the one in force at the message's end|packages/mindstone-gateway/src/pi-session-executor.ts|inForce: () => sentLimitAtMessageEnd,|inForce: () => latestSentLimit,|unit: sent output limit: the one in force at the message's end is kept when a later request is sent
the cut is measured against the catalog's maxTokens, not the session's|packages/mindstone-gateway/src/pi-session-executor.ts|asked: count(windowSessionModel(model, this.#contextManagement).maxTokens)|asked: count((model as { maxTokens?: unknown }).maxTokens)|reason-short-w64-sliding: every turn says exactly what it should
the turn's reply budget is not passed to the rule|packages/mindstone-gateway/src/pi-session-executor.ts|modules.isContextOverflow, { sent: sentLimits.inForce(), asked: count(windowSessionModel(model, this.#contextManagement).maxTokens) });|modules.isContextOverflow);|reason-cut-auto: every turn says exactly what it should
a cut budget counts as full without usage|packages/mindstone-gateway/src/pi-session-executor.ts|return output.written <= PI_MUTE_MAX_WRITTEN_CHARS ? "length_no_usage" : undefined;|return output.written <= PI_MUTE_MAX_WRITTEN_CHARS ? "length_no_usage" : budget?.sent !== undefined && budget.sent < budget.asked ? "length_usage" : undefined;|unit: window-full rule: no usage: a cut budget changes nothing
the rule reads only the line, not a cut budget|packages/mindstone-gateway/src/pi-session-executor.ts|const cut = budget?.sent !== undefined && |const cut = Number.isNaN(0) && budget?.sent !== undefined && |reason-cut-auto: every turn says exactly what it should;unit: window-full rule: reasoning that spent a budget Pi cut, room to spare by the provider's count, is full
the limit is read from every request of a call, not its first|packages/mindstone-gateway/src/pi-session-executor.ts|          if (!read) {|          if (true) {|unit: sent output limit: a cache warmer replay in the same call (maxTokens 1) doesn't replace the call's first limit
the cut rule is rule (b), below the declared maxTokens|packages/mindstone-gateway/src/pi-session-executor.ts|budget.asked > 0 && budget.sent < budget.asked && usage.output >= budget.sent|budget.asked > 0 && usage.output < budget.asked|unit: window-full rule: a provider cap below the model's maxTokens, with the budget not cut, is not full
EOT

# mutate <file> <find> <replace> <target>: the edit, refused unless the text is there exactly once.
mutate() {
  FIND="$2" REPLACE="$3" TARGET="$4" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'
}

# The parse sweep: every mutant's file must still parse as TypeScript, or the mutant is broken, never a kill.
if ! anchors_only; then
  broken=0
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    IFS='|' read -r name file find replace expected <<<"${line}"
    cp "${PROJECT_ROOT}/${file}" "${WORK}/sweep.ts"
    if ! mutate "${file}" "${find}" "${replace}" "${WORK}/sweep.ts" 2>/dev/null; then continue; fi
    if ! SWEEP="${WORK}/sweep.ts" node -e '
      const ts = require("typescript");
      const source = require("fs").readFileSync(process.env.SWEEP, "utf8");
      const out = ts.transpileModule(source, { reportDiagnostics: true, compilerOptions: { module: ts.ModuleKind.ESNext, target: ts.ScriptTarget.ES2022 } });
      const errors = (out.diagnostics ?? []).filter((d) => d.category === ts.DiagnosticCategory.Error);
      if (errors.length > 0) { console.error(ts.flattenDiagnosticMessageText(errors[0].messageText, "\n")); process.exit(1); }'; then
      echo "DOES NOT PARSE: ${name}"; broken=$((broken + 1))
    fi
  done <<<"${MUTANTS}"
  (( broken == 0 )) || { echo "${broken} mutant(s) don't parse"; exit 1; }
  echo "parse sweep: every mutant parses"
fi

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep -E "^FAIL" "${WORK}/smoke.log" | head -5; tail -10 "${WORK}/smoke.log"; exit 1; fi
anchors_only || CHECKS="$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log")"
anchors_only || echo "unmutated copy: smoke passes (${CHECKS} checks)"
if ! anchors_only && ! run_chat_stream; then echo "the unmutated copy fails the chat-stream smoke:"; grep -E "^FAIL" "${WORK}/chat-stream.log" | head -3; tail -10 "${WORK}/chat-stream.log"; exit 1; fi
anchors_only || echo "unmutated copy: chat-stream smoke passes"

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  IFS='|' read -r name file find replace expected <<<"${line}"
  # MUTANT_ONLY=<text>[;<text>...]: run only the mutants whose name contains one of them.
  if ! anchors_only && [[ -n "${MUTANT_ONLY:-}" ]]; then
    wanted=0
    IFS=';' read -r -a parts <<<"${MUTANT_ONLY}"
    for part in "${parts[@]}"; do [[ "${name}" == *"${part}"* ]] && wanted=1; done
    if [[ "${wanted}" -eq 0 ]]; then total=$((total - 1)); continue; fi
  fi
  rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/"
  if ! mutate "${file}" "${find}" "${replace}" "${WORK}/tree/${file}"; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then echo "DOES NOT BUILD: ${name}"; tail -5 "${WORK}/build.log"; survivors+=("${name} (does not build)"); continue; fi
  if [[ "${expected}" == "chat-stream: "* ]]; then
    if run_chat_stream; then echo "SURVIVED: ${name}"; survivors+=("${name}"); continue; fi
    if grep -qxF "FAIL: ${expected#chat-stream: }" "${WORK}/chat-stream.log"; then
      echo "killed: ${name} (chat-stream FAIL: ${expected#chat-stream: })"
    else
      echo "FAILED ANOTHER WAY: ${name} (expected chat-stream FAIL: ${expected#chat-stream: })"; grep -E "^FAIL" "${WORK}/chat-stream.log" | head -3
      survivors+=("${name} (not killed by its check)")
    fi
    continue
  fi
  if run_smoke; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
    continue
  fi
  reported="$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log" || true)"
  if [[ "${reported}" != "${CHECKS}" ]]; then
    # A kill needs the whole smoke to have run: a crash or a hang that stops it early fails checks for the wrong reason.
    echo "STOPPED EARLY: ${name} (${reported} of ${CHECKS} checks reported)"; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (the smoke stopped early)")
    continue
  fi
  missing=()
  IFS=';' read -r -a wanted_checks <<<"${expected}"
  for wanted_check in "${wanted_checks[@]}"; do grep -qF "FAIL ${wanted_check}" "${WORK}/smoke.log" || missing+=("${wanted_check}"); done
  if [[ ${#missing[@]} -eq 0 ]]; then
    echo "killed: ${name} ($(for c in "${wanted_checks[@]}"; do printf 'FAIL %s; ' "${c}"; done)ok $(grep -c "^ok " "${WORK}/smoke.log") of ${CHECKS})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${missing[*]})"; grep -E "^FAIL" "${WORK}/smoke.log" | head -3
    survivors+=("${name} (not killed by its checks)")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish context-fill "exactly once"; fi

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their checks:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Context fill mutation check passed (${total} mutants)."
