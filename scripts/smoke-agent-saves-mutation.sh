#!/usr/bin/env bash
# Mutation check for the agent's own saves (#342 PR B): each guard is turned off in a copy of the tree, the copy
# is built, and scripts/smoke-agent-saves.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's port (base+86), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-saves-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent saves mutation check =="

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-agent-saves.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Agent saves smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
quote check removed (any quote is accepted)|packages/mindstone-core/src/memory/agent-saves.ts|  return { ok: false, reason: fragment ? "quote_not_a_clause" : "quote_not_in_message" };|  return { ok: true, quote: wanted, index: 0, matches: 0 };
clause boundaries removed (a fragment passes)|packages/mindstone-core/src/memory/agent-saves.ts|    if (startsClause(owner.text, owner.breaks, at) && endsClause(owner.text, owner.breaks, at + quote.length)) return "clause";|    return "clause";
invisible characters allowed|packages/mindstone-core/src/memory/agent-saves.ts|return { ok: false, reason: "quote_invisible" };|void PERSONA_TEXT_INVISIBLE;
attached-file text not taken out|packages/mindstone-core/src/memory/agent-saves.ts|    text = `${text.slice(0, start)}|    void `${text.slice(0, start)}
quoted excerpts not taken out|packages/mindstone-core/src/memory/agent-saves.ts|.filter((line) => !/^\s*>/.test(line))|.filter((line) => line === line)
an unparsable file block is parsed anyway|packages/mindstone-core/src/memory/agent-saves.ts|text.indexOf(FENCE_CLOSE, close + 1) >= 0|false
a colon starts a clause (a label is dropped)|packages/mindstone-core/src/memory/agent-saves.ts|const CLAUSE_END = /[.!?;]/;|const CLAUSE_END = /[.!?;:]/;
a dot inside a word or number ends a clause|packages/mindstone-core/src/memory/agent-saves.ts|  if (!spaceOrEnd(text, j)) return false;|  void spaceOrEnd;
a lone CR read as a line break before quoted excerpts are removed|packages/mindstone-core/src/memory/agent-saves.ts|  let text = message.replace(|  let text = message.replace(/\r/g, String.fromCharCode(10)).replace(
stand-in notes kept|packages/mindstone-core/src/memory/agent-saves.ts|  for (const standIn of [CONSOLE_ATTACHMENT_ONLY_TEXT, ...(options.standIns ?? [])]) {|  for (const standIn of [CONSOLE_ATTACHMENT_ONLY_TEXT, ...(options.standIns ?? [])].slice(0, 0)) {
an abbreviation's dot before a lowercase word ends a sentence|packages/mindstone-core/src/memory/agent-saves.ts|  return text[k] !== "." {PIPE}{PIPE} !LOWERCASE.test(text[j + 1] ?? "");|  return true;
is and was matched inside words (this, his)|packages/mindstone-core/src/memory/agent-saves.ts|(?:is{PIPE}was)(?![A-Za-z])|(?:is{PIPE}was)
a dash separator needs no space before it (code-review)|packages/mindstone-core/src/memory/agent-saves.ts|{PIPE}\\s{1,3}(?:->{PIPE}-))|{PIPE}\\s{0,3}(?:->{PIPE}-))
memory.agentSaves.enabled back on is free (isBool)|packages/mindstone-gateway/src/admin-api.ts|{ pattern: "memory.agentSaves.enabled", value: autoRecallOffOrUnchanged },|{ pattern: "memory.agentSaves.enabled", value: isBool },
an image note keeps its line breaks|packages/mindstone-gateway/src/turn-images.ts|.replace(/\]/g, ")").replace(/[|.replace(/\]/g, ")").replace(/(?!)[
owner-turn gate removed|packages/mindstone-gateway/src/agent-saves.ts|  if (!agentSaveTurnTrusted(turn)) return [];|  void agentSaveTurnTrusted;
a bare service-token caller gets the tools|packages/mindstone-gateway/src/agent-saves.ts|  if (turn.consoleOwner !== true) return false;|  void turn.consoleOwner;
a connector turn gets the tools|packages/mindstone-gateway/src/agent-saves.ts|  if (!learningSourceAllowed(owner.source)) return false;|  void learningSourceAllowed;
someone else's words as the owner's message (learningTurnHasOutsideText)|packages/mindstone-gateway/src/agent-saves.ts|  if (learningTurnHasOutsideText(turn.entries, owner)) return false;|  void learningTurnHasOutsideText;
an edit or regenerate gets the tools|packages/mindstone-gateway/src/agent-saves.ts|  return !turn.rewindRequested;|  return true;
memory.agentSaves.enabled false ignored|packages/mindstone-gateway/src/agent-saves.ts|  if (config?.memory?.agentSaves?.enabled === false) return [];|  void config?.memory?.agentSaves;
source id taken from the model, not the turn|packages/mindstone-gateway/src/agent-saves.ts|            ownerMessageId: checked.source.id,\n            ...(checked.source.at ? { ownerMessageAt|            ownerMessageId: typeof params.source_message_id === "string" ? params.source_message_id : checked.source.id,\n            ...(checked.source.at ? { ownerMessageAt
#407 one word is enough (min words 1)|packages/mindstone-core/src/memory/agent-saves.ts|export const AGENT_SAVE_QUOTE_MIN_WORDS = 2;|export const AGENT_SAVE_QUOTE_MIN_WORDS = 1;
#407 scripts without spaces not split into words (a Chinese sentence is one word)|packages/mindstone-core/src/memory/agent-saves.ts|    count += Math.max(1, words);|    count += Math.min(1, words);
#407 cap back to 3|packages/mindstone-core/src/memory/agent-saves.ts|export const AGENT_SAVE_MAX_PER_TURN = 10;|export const AGENT_SAVE_MAX_PER_TURN = 3;
#407 the over-cap refusal doesn't name its quote|packages/mindstone-gateway/src/agent-saves.ts|  return JSON.stringify(line.length > 200 ? `${line.slice(0, 197)}...` : line);|  return line.length > 200 ? "" : "";
#407 from earlier: any user entry, ledger not consulted|packages/mindstone-gateway/src/agent-saves.ts| {PIPE}{PIPE} !ledger.has(entry.id)) continue;|) continue;
#407 from earlier: any role (replies, tool results)|packages/mindstone-gateway/src/agent-saves.ts|    if (entry.role !== "user" {PIPE}{PIPE} typeof entry.id|    if (typeof entry.id
#407 from earlier: owner-text cleaning skipped (file text, blockquotes)|packages/mindstone-gateway/src/agent-saves.ts|    const quotable = quotableOwnerText(entry.text, { standIns: AGENT_SAVE_STAND_INS });|    const quotable = { ok: entry.text.length >= 0, text: entry.text };
#407 from earlier: source and outside-text checks removed|packages/mindstone-gateway/src/agent-saves.ts|    if (!learningSourceAllowed(entry.source) {PIPE}{PIPE} learningTurnHasOutsideText(entries as TranscriptEntry[], entry)) continue;|    void learningSourceAllowed;
#407 an edit doesn't take messages out of the ledger|packages/mindstone-gateway/src/agent-saves.ts|  forgetTakenBackOwnerMessages(turn, deps.paths, deps.appendEvent);|  void forgetTakenBackOwnerMessages;
#407 a rewind without exact ids leaves the ledger|packages/mindstone-gateway/src/agent-saves.ts|ids: exact ? change.retracted : "all"|ids: exact ? change.retracted : []
#407 the owner's message not recorded in the ledger|packages/mindstone-gateway/src/agent-saves.ts|    recordAgentSaveOwnerMessage({ sessionKey|    void ({ sessionKey
#407 the oldest matching message cited, not the newest|packages/mindstone-core/src/memory/agent-saves.ts|      if (index < 0) index = at;|      index = at;
#407 a quote may span two messages|packages/mindstone-gateway/src/agent-saves.ts|    const quoted = findOwnerQuote(params.quote, candidates.map((candidate) => candidate.text), maxChars);|    const quoted = findOwnerQuote(params.quote, [candidates.map((candidate) => candidate.text).join(" ")], maxChars);
#407 provenance is the current message, not the matched one|packages/mindstone-gateway/src/agent-saves.ts|            ownerMessageId: checked.source.id,\n            ...(checked.source.at|            ownerMessageId,\n            ...(checked.source.at
#407 provenance time not recorded|packages/mindstone-core/src/memory/learning.ts|[`source_message_at: ${frontmatterValue(input.sourceMessageAt, 40)}`]|[]
#407 a bad from is taken as current|packages/mindstone-gateway/src/agent-saves.ts|    if (!from) return { ok: false, result: refuse("bad_from") };|    void from;
#407 the ledger read for another session|packages/mindstone-core/src/memory/agent-saves.ts| {PIPE}{PIPE} parsed.sessionKey !== sessionKey {PIPE}{PIPE}| {PIPE}{PIPE}
kind check removed|packages/mindstone-gateway/src/agent-saves.ts|!(AGENT_MEMORY_SAVE_KINDS as readonly string[]).includes(kind)) return refuse("bad_kind");|false) return refuse("bad_kind");
per-turn cap removed (memory_save)|packages/mindstone-gateway/src/agent-saves.ts|check("agent_memory_save", calls,|check("agent_memory_save", 1,
per-turn cap removed (working_note_add)|packages/mindstone-gateway/src/agent-saves.ts|check("agent_working_note_add", calls,|check("agent_working_note_add", 1,
tool-result injection path saves (the quote may come from anything in the conversation)|packages/mindstone-gateway/src/agent-saves.ts|  const quotable = quotableOwnerText(owner.text ?? "", { standIns: AGENT_SAVE_STAND_INS });|  const quotable = quotableOwnerText(turn.entries.map((entry) => entry.text ?? "").join(" "), { standIns: AGENT_SAVE_STAND_INS });
credential (token-shape) detector removed|packages/mindstone-core/src/memory/agent-saves.ts|  const hit = detectClassified(text)[0];|  const hit = detectClassified(text, { categories: { credential: false } })[0];
labelled secrets allowed|packages/mindstone-core/src/memory/agent-saves.ts|  if (LABELLED_SECRET.test(text) |  if (false 
dedupe removed (memory)|packages/mindstone-core/src/memory/agent-saves.ts|  if (existing) return { outcome: "duplicate", id: existing.id, storedKind: existing.kind, text };|  void existing;
dedupe removed (note)|packages/mindstone-core/src/memory/agent-saves.ts|  if (same) return { outcome: "duplicate", itemId: same.id, line };|  void same;
a rule the full note drops still rewrites the note|packages/mindstone-core/src/memory/agent-saves.ts|  if (!added) return { outcome: "not_kept", line };\n  writeWorkingNote(applied.state, input.paths);|  writeWorkingNote(applied.state, input.paths);\n  if (!added) return { outcome: "not_kept", line };
audit events not emitted|packages/mindstone-gateway/src/agent-saves.ts|      deps.appendEvent({ sessionKey: turn.sessionKey,|      void ({ sessionKey: turn.sessionKey,
the saving and proposing lines are not added to the prompt|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|lines.push(...SAVE_TOOLS_WHEN_TO_USE);|void SAVE_TOOLS_WHEN_TO_USE;
#408 review R1: the edit's pruning skipped when saves are off|packages/mindstone-gateway/src/agent-saves.ts|  forgetTakenBackOwnerMessages(turn, deps.paths, deps.appendEvent);\n  if (config?.routing?.pi?.noExtensions) return [];\n  if (config?.memory?.agentSaves?.enabled === false) return [];|  if (config?.routing?.pi?.noExtensions) return [];\n  if (config?.memory?.agentSaves?.enabled === false) return [];\n  forgetTakenBackOwnerMessages(turn, deps.paths, deps.appendEvent);
#408 review R2: only the first taken-back id leaves the ledger|packages/mindstone-gateway/src/agent-saves.ts|ids: exact ? change.retracted : "all"|ids: exact ? change.retracted.slice(0, 1) : "all"
#408 review R3: an earlier message with an unsplittable file block quotable raw|packages/mindstone-gateway/src/agent-saves.ts|    if (!quotable.ok) continue;|    if (!quotable.ok) { out.push({ id: entry.id, text: entry.text }); continue; }
#408 review R4: an unsplittable current message searched raw with from earlier|packages/mindstone-gateway/src/agent-saves.ts|    if (quotable.ok) candidates.push({ id: ownerMessageId, ...(typeof owner.timestamp === "string" ? { at: owner.timestamp } : {}), text: quotable.text });\n    else if (from === "current") return { ok: false, result: refuse(quotable.reason) };|    if (!quotable.ok && from === "current") return { ok: false, result: refuse(quotable.reason) };\n    candidates.push({ id: ownerMessageId, text: quotable.ok ? quotable.text : (owner.text ?? "") });
#408 review R5: the secret check skipped for earlier quotes|packages/mindstone-gateway/src/agent-saves.ts|    const secret = agentQuoteSecret(quoted.quote);|    const secret = from === "earlier" ? undefined : agentQuoteSecret(quoted.quote);
#408 review R6: the outside-text check removed for earlier messages|packages/mindstone-gateway/src/agent-saves.ts|    if (!learningSourceAllowed(entry.source) {PIPE}{PIPE} learningTurnHasOutsideText(entries as TranscriptEntry[], entry)) continue;|    if (!learningSourceAllowed(entry.source)) continue;
#408 review R7: the source check removed for earlier messages|packages/mindstone-gateway/src/agent-saves.ts|    if (!learningSourceAllowed(entry.source) {PIPE}{PIPE} learningTurnHasOutsideText(|    if (learningTurnHasOutsideText(
#408 review R8: a ledger with a malformed entry read anyway|packages/mindstone-core/src/memory/agent-saves.ts| {PIPE}{PIPE} !parsed.messages.every(isLedgerEntry)) return [];|) return []; void isLedgerEntry;
#408 review R9: the ledger cap not applied|packages/mindstone-core/src/memory/agent-saves.ts|messages: messages.slice(-AGENT_SAVE_LEDGER_MAX)|messages: messages
#408 review R10: tool-role entries quotable from earlier (replies still excluded)|packages/mindstone-gateway/src/agent-saves.ts|    if (entry.role !== "user" {PIPE}{PIPE} typeof entry.id|    if ((entry.role !== "user" && entry.role !== "tool") {PIPE}{PIPE} typeof entry.id
#408 review S2-2: another person's earlier message quotable (sender not compared)|packages/mindstone-gateway/src/agent-saves.ts|    if (entry.source?.senderId !== sender) continue;\n|
#408 review S2-2: a current message with no sender quotes earlier messages with none|packages/mindstone-gateway/src/agent-saves.ts|  if (typeof sender !== "string" {PIPE}{PIPE} !sender) return [];|  void sender;
#408 review N1: short labels (pass, pwd, pw, code) without a separator allowed|packages/mindstone-core/src/memory/agent-saves.ts|(?:pin{PIPE}passcode{PIPE}password{PIPE}pass{PIPE}pwd{PIPE}pw{PIPE}code{PIPE}ssn{PIPE}cvv)|(?:pin{PIPE}passcode{PIPE}password{PIPE}ssn{PIPE}cvv)
#408 review N1: a bare alarm code allowed|packages/mindstone-core/src/memory/agent-saves.ts|alarm\s{1,3}(?:code|alxrm\s{1,3}(?:code
#408 review N2: a failed ledger cleanup not remembered|packages/mindstone-gateway/src/agent-saves.ts|    LEDGER_CLEANUP_FAILED.add(ledgerKey(turn.sessionKey, paths));|    void LEDGER_CLEANUP_FAILED;
#408 review N2: earlier messages read after a failed cleanup|packages/mindstone-gateway/src/agent-saves.ts|    if (agentSaveLedgerUntrusted(turn.sessionKey, turn.entries, deps.paths)) return [];|    void agentSaveLedgerUntrusted;
#408 review N5: past the cap, a secret echoed with a retry offered|packages/mindstone-gateway/src/agent-saves.ts|        const saveable = found.ok && !agentQuoteSecret(found.quote);|        const saveable = found.ok;
#408 review N5: past the cap, any quote echoed with a retry offered|packages/mindstone-gateway/src/agent-saves.ts|        const saveable = found.ok && !agentQuoteSecret(found.quote);|        const saveable = Boolean(params.quote);
#408 security review H1: digits typed in groups after a label allowed|packages/mindstone-core/src/memory/agent-saves.ts|(?:[0-9](?:[ -]?[0-9]){3}{PIPE}(?=[^\s0-9]*[0-9])\S{4,})|(?:(?=[^\s0-9]*[0-9])\S{4,})
#408 security review M1: from earlier reaches every ledgered message (no window)|packages/mindstone-gateway/src/agent-saves.ts|    if (seen > max) break;|    if (seen > Infinity) break;
#408 security review M1: a rule saved from an earlier message|packages/mindstone-gateway/src/agent-saves.ts|        if (kind === "rule" && checked.source.id !== ownerMessageId) return refuse("rule_from_earlier");|        if (false) return refuse("rule_from_earlier");
#408 security review L1: short quotes shaped like a code allowed|packages/mindstone-core/src/memory/agent-saves.ts|  if (shortQuoteLooksLikeCode(text)) return "short_code";|  void shortQuoteLooksLikeCode;
#408 security review L1: a short quote's digit run not checked|packages/mindstone-core/src/memory/agent-saves.ts|  return /(?<![0-9])[0-9](?:[ -]?[0-9]){3,}/.test(text) {PIPE}{PIPE} text.split(|  return text.split(
#408 security review L2: a failed cleanup not recorded in the transcript|packages/mindstone-gateway/src/agent-saves.ts|      appendEvent?.({ sessionKey: turn.sessionKey, agentId: turn.agentId ?? "",|      void ({ sessionKey: turn.sessionKey, agentId: turn.agentId ?? "",
#408 security review L2: the transcript's record of a failed cleanup not read|packages/mindstone-gateway/src/agent-saves.ts|LEDGER_CLEANUP_FAILED.has(ledgerKey(sessionKey, paths)) {PIPE}{PIPE} entries.some(|LEDGER_CLEANUP_FAILED.has(ledgerKey(sessionKey, paths)) {PIPE}{PIPE} false && entries.some(
#408 security review L3: every call past the cap searches the conversation|packages/mindstone-gateway/src/agent-saves.ts|      if (over <= AGENT_SAVE_MAX_PER_TURN) {|      if (over <= Infinity) {
#408 security review L3: calls past twice the cap not recorded|packages/mindstone-gateway/src/agent-saves.ts|      else if (over === AGENT_SAVE_MAX_PER_TURN + 1) record(|      else if (false) record(
#797 RE1 the render shows an item's text as written (the shared check removed)|packages/mindstone-core/src/memory/working-note.ts|`- [${item.class}] ${workingNoteFrameText(item.text)}`|`- [${item.class}] ${item.text}`
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
src, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
if norm(replace) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(replace).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # Which checks failed (units U*, gateway G*, the frame rows AS*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL ([UG][0-9]+|AS[0-9]+)' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish agent-saves "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Agent saves mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Agent saves mutation check passed: all ${killed} mutants killed."
