#!/usr/bin/env bash
# Mutation check for the persona proposal block guards (#416, scripts/smoke-persona-proposal-block.sh): each guard is
# broken in a copy of the tree, the copy is built, and the smoke must fail on the check named for that mutant (a
# failure on some other check, or a crash, does not count as a kill). Every mutant must build: a mutant that doesn't
# compile is a failure of this check, never a kill. The working tree is never changed: mutants are built in a
# temporary copy that links node_modules and vendor. No ports.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-proposal-block-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Persona proposal block mutation check (#416) =="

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
build() { (cd "${WORK}/tree" && npx tsc -b packages/mindstone-core packages/mindstone-gateway --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-persona-proposal-block.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Persona proposal block smoke passed." "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | the check that must fail (start of its FAIL line) | file | text to find (exactly once; {NL} is a line break;
# {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
listed ids aren't narrowed|q4 recorded with the unknown skills left out|packages/mindstone-core/src/channels/approval.ts|      if (have.includes(id)) return true;|      if (have.includes(id) {PIPE}{PIPE} id.length > 0) return true;
an all-unknown skills list becomes every skill|never widened: every listed skill unknown is refused, not all skills|packages/mindstone-core/src/channels/approval.ts|  if (listed.skills.length && !skills.length) return|  if (listed.skills.length < 0 && !skills.length) return
an all-unknown KB list becomes every KB|never widened: every listed shared KB unknown is refused|packages/mindstone-core/src/channels/approval.ts|  if (listed.knowledgebases.length && !knowledgebases.length) return|  if (listed.knowledgebases.length < 0 && !knowledgebases.length) return
the listed cap back at 12|q4 with the test skills installed: recorded with all 16|packages/mindstone-core/src/channels/approval.ts|  listed: 40,|  listed: 12,
no listed cap to speak of|refused: a list over its cap|packages/mindstone-core/src/channels/approval.ts|  listed: 40,|  listed: 4000,
an unknown persona field is ignored|refused: a field the persona doesn't have|packages/mindstone-core/src/channels/approval.ts|.some((key) => !PERSONA_PROPOSAL_FIELDS.includes(key))|.some((key) => key === "" && !PERSONA_PROPOSAL_FIELDS.includes(key))
a refusal isn't logged|refused: bad JSON (a trailing comma)|packages/mindstone-core/src/channels/approval.ts|    if (/network{PIPE}skill/.test(drop.reason)) continue;|    if (drop.reason.length > 0) continue;
the log line carries the reason text|refused: bad JSON (a trailing comma)|packages/mindstone-core/src/channels/approval.ts|    params.logProposal?.(`[mindstone] persona proposal ${what} (${drop.reason}|    params.logProposal?.(`[mindstone] persona proposal ${what} ${JSON.stringify(drop.text)} (${drop.reason}
the reply doesn't name the ids left out|q4 reply holds no part of the block|packages/mindstone-core/src/channels/approval.ts|    droppedText ? `${PERSONA_DROPPED_NOTE_START}${droppedText}.)` : "",|    "",
the card doesn't name the ids left out|q4 recorded with the unknown skills left out|packages/mindstone-core/src/channels/approval.ts|${droppedText ? `; dropped: ${droppedText}` : ""}`,|`,
the last reply's refusal isn't read back|model-facing reason on the next owner turn|packages/mindstone-core/src/channels/approval.ts|    if (event === "persona_proposal_dropped" && (reason === "invalid_proposal"|    if (event === "persona_proposal_dropped" && entry.id === "" && (reason === "invalid_proposal"
a recorded proposal is told to propose again|model-facing note when recorded with ids left out: not asked to propose again|packages/mindstone-core/src/channels/approval.ts|  if (recorded.length) return `The persona proposal in your last reply is waiting for the owner's approval. The runtime recorded: ${recorded.join("; ")}. Don't propose it again for that unless the owner asks for changes.`;|  if (recorded.length) return `The persona proposal in your last reply wasn't saved. The runtime recorded: ${recorded.join("; ")}. If the owner still wants a persona, fix that and propose it again.`;
the instructions drop the feedback|model-facing reason on the next owner turn|packages/mindstone-core/src/persona/create.ts|  const feedback = lastProposalFeedback?.trim() ? [lastProposalFeedback.trim()] : [];|  const feedback = lastProposalFeedback === "never" ? [lastProposalFeedback] : [];
the guidance invites listing every id again|guidance asks for the skills the persona needs, not all|packages/mindstone-core/src/persona/create.ts|List only the ones this persona needs from these, not all of them (or leave a list out: no skills listed means every skill)|List only these (or leave a list out)
a part's indent is trimmed in the stream|an indented example at the start of the reply or of a part is never proposed|packages/mindstone-core/src/channels/approval.ts|        text = partStart(incoming);|        text = incoming.replace(/^\s+/, "");
a short indent at a part's start is kept|a part starting with one to three spaces shows without them|packages/mindstone-core/src/channels/approval.ts|  return indentWidth(indent) >= 4 ? rest : rest.slice(indent.length);|  return rest;
a blockquoted fence is real|a blockquote with words before the opener is an example, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    const real = quoteDepth === 0;|    const real = quoteDepth >= 0;
a fence's info doesn't name its kind|two blocks: one recorded, neither shown|packages/mindstone-core/src/channels/proposal-blocks.ts|    const named = KIND_INFO.exec(info.trim())?.[1];|    const named = KIND_INFO.exec(info.trim() + "x")?.[1];
JSON on a fence's info line isn't read (D4)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    const withJson = KIND_INFO_WITH_JSON.exec(info.trim())?.[1];|    const withJson = KIND_INFO_WITH_JSON.exec(info.trim() + "x}")?.[2];
a bare fence with the kind on its first line isn't a block (D3)|D3: a bare fence whose first line is the kind is a block|packages/mindstone-core/src/channels/proposal-blocks.ts|    const kindOnNextLine = !info.trim() && contentStart < closeStart ?|    const kindOnNextLine = !info.trim() && contentStart < 0 ?
an unclosed block runs to the end (no D6)|an unclosed block with multi-line JSON: the text after the JSON stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    const cut = Boolean(after && tail.trim() && (open {PIPE}{PIPE}|    const cut = Boolean(after && tail.trim() && tail.length < 0 && (open {PIPE}{PIPE}
a later code block's fence keeps the text inside the block (D6)|an unclosed block, then a closed code block later: the text between stays|packages/mindstone-core/src/channels/proposal-blocks.ts|(open {PIPE}{PIPE} /(?:^{PIPE}\n)[ \t]{0,3}(?:`{3,}{PIPE}~{3,})/.test(tail)));|(open));
any JSON has the proposal's shape|PM (b) refined: a same-line JSON without the proposal's shape stays as text|packages/mindstone-core/src/channels/proposal-blocks.ts|    return hasPersonaProposalShape(JSON.parse(json));|    return JSON.parse(json) !== undefined;
a doubled opener across lines isn't dropped (D5)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|          if (OPENER_LINE.test(masked.slice(le + 1, nextEnd))) {|          if (OPENER_LINE.test(masked.slice(le + 1, nextEnd)) && le < 0) {
a doubled opener inside a fence isn't skipped (D5)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (!OPENER_LINE.test(line)) return at;|    if (!OPENER_LINE.test(line) {PIPE}{PIPE} at >= 0) return at;
a tripled opener keeps its first opener|a tripled opener is one block, never streamed|packages/mindstone-core/src/channels/proposal-blocks.ts|  while (TRAILING_OPENER.test(out)) out = out.replace(TRAILING_OPENER, "");|  if (TRAILING_OPENER.test(out)) out = out.replace(TRAILING_OPENER, "");
the stream shows an unclosed real fence|unterminated, a whole one-line body, prose after: recorded, the prose stays|packages/mindstone-core/src/channels/proposal-blocks.ts|      if (stream && open && fence.end >= masked.length) { heldAt = fence.start; break; }|      if (stream && open && fence.end < 0) { heldAt = fence.start; break; }
a leading byte-order mark shifts the offsets|the classifier reads a leading byte-order mark at the right offsets|packages/mindstone-core/src/channels/proposal-blocks.ts|  const shift = source.startsWith("\uFEFF") ? 1 : 0;|  const shift = 0;
the stream shows the ticket's shape before its JSON ends|q4 with a CR or CRLF at the end|packages/mindstone-core/src/channels/proposal-blocks.ts|          if (!after) { heldAt = openerStart; break; }{NL}          const json|          if (!after) { heldAt = -1; break; }{NL}          const json
a part's indent is trimmed when stored|an indented example at the start of the reply or of a part is never proposed|packages/mindstone-core/src/channels/approval.ts|  return text.trim() ? partStart(text).trimEnd() : "";|  return text.trim();
indented code isn't an example|an indented code line with words before the opener is never proposed|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (token.type === "codeIndented") {|    if (token.type === "codeIndented" && start < 0) {
the stream shows a partial line after a quoted fence raw|a quoted fence, then a real fence on the next line: the stream never shows the real one|packages/mindstone-core/src/channels/proposal-blocks.ts|      if (!closed && end >= textEnd && quoteDepth === 0 && listDepth === 0) {|      if (!closed && end >= textEnd) {
HTML blocks are examples again|HTML blocks are read as the text they are shown as (PM ruling): a block after <details> is proposed (H1)|packages/mindstone-core/src/channels/proposal-blocks.ts|      // Shown as literal text (PM ruling): read as text, but not a place a stream can settle in.|      codeRanges.push([start, end]);
a quote's lazy line is quoted (no D8)|D8: a same-line block on a quote's lazy line is read at the quote's parent level (Q1)|packages/mindstone-core/src/channels/proposal-blocks.ts|  return QUOTED_LINE.test(text.slice(lineStart(text, at), at + 1));|  return QUOTED_LINE.test(text.slice(lineStart(text, at), at + 1)) {PIPE}{PIPE} at >= 0;
a closed code block wrapping an example is taken as the block's close (D7)|D7: a fenced example right after a same-line block keeps its own fence|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (opened?.closed && opened.wrapsExample) return|  if (opened?.closed && opened.wrapsExample && le < 0) return
a wrapper needn't be closed (D7)|D7: a longer closing line is the block's close when the code block it would open never closes|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (opened?.closed && opened.wrapsExample) return|  if (opened && opened.wrapsExample) return
the block's own run isn't its close (D7)|D7: a block's own fence run closes it, even when the code block it would open holds an example of the other fence|packages/mindstone-core/src/channels/proposal-blocks.ts|  const sameRun = /(`{3,}{PIPE}~{3,})/.exec(text.slice(le + 1, next))?.[1] === openerRun;|  const sameRun = openerRun === "";
a stray fence-only line is left (D7)|a closing fence indented four spaces under an unindented opener leaves no stray fence|packages/mindstone-core/src/channels/proposal-blocks.ts|  return { end: beforeBreak(next), words: false, tookFence: true };|  return { end: beforeBreak(le), words: false, tookFence: false };
a closing line takes a CRLF's CR|CRLF: a block's closing line leaves the line break whole, on both paths|packages/mindstone-core/src/channels/proposal-blocks.ts|  const beforeBreak = (at: number) => (text[at] === "\n" && text[at - 1] === "\r" ? at - 1 : at);|  const beforeBreak = (at: number) => at;
words after the JSON always make a persona's text|PM (b) refined: a same-line JSON with the proposal's shape is a block even when it doesn't validate|packages/mindstone-core/src/channels/proposal-blocks.ts|  return kind === "persona" ? personaShaped(json) : !words;|  return kind === "persona" ? personaShaped(json) && !words : !words;
D4 with words skips the shape (B2)|ruling (b) on D4 with words: a fence's info-line JSON without the shape, words after, is text, no note (B2, B3)|packages/mindstone-core/src/channels/proposal-blocks.ts|        if (!textFormIsBlock(fence.kind, json, true)) {|        if (!textFormIsBlock(fence.kind, json, true) && json === "") {
an unterminated same-line persona block runs to the end (B4)|a same-line { that never closes is text, not a block swallowing the rest of the reply (B4)|packages/mindstone-core/src/channels/proposal-blocks.ts|          // A JSON that never ends has no shape: a persona's is text (B4); another kind's runs to the end.{NL}          if (kind === "persona") { cursor = afterOpener; continue; }|          // (mutated)
no space after the backticks (SP1)|a space after the backticks: the ticket's same-line shape is still a block (SP1)|packages/mindstone-core/src/channels/proposal-blocks.ts|const NAME = `[ \\t]*(?:|const NAME = `(?:
the stream shows a partial opener with a space after the backticks (SP1)|a space after the backticks: the ticket's same-line shape is still a block (SP1)|packages/mindstone-core/src/channels/approval.ts|(?:`{3,}{PIPE}~{3,})[ \t]*(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-(?:memory|(?:`{3,}{PIPE}~{3,})(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-(?:memory
a byte-order mark line is settled (C3)|a byte-order mark mid-reply before an indented opener is paragraph text: one block, on both paths (C3)|packages/mindstone-core/src/channels/proposal-blocks.ts|/^[^ \t\r\n\uFEFF]/.test(line)|/^[^ \t\r\n]/.test(line)
a line in a container is settled|a long ````-fenced example with a proposal deep inside streams as code (the stream keeps the fence's opening lines)|packages/mindstone-core/src/channels/proposal-blocks.ts| && !inRanges(parsed.containerRanges, start))) &&| && start >= 0)) &&
a top-level list item isn't settled|a long list streams as it is written (the stream settles at each top-level item) and ends as stored|packages/mindstone-core/src/channels/proposal-blocks.ts|      (parsed.topItemStarts.has(start) {PIPE}{PIPE}|      (start < 0 {PIPE}{PIPE}
a line inside a region is settled|the words after a same-line block start a line of their own, and the stream never settles inside the block|packages/mindstone-core/src/channels/proposal-blocks.ts|      !regions.some((region) => region.start < start && start <= region.end)|      regions.length >= 0
the stream keeps no fence lead|a long ````-fenced example with a proposal deep inside streams as code (the stream keeps the fence's opening lines)|packages/mindstone-core/src/channels/proposal-blocks.ts|      lead = replyText.slice(fenceLine, firstEnd + 1);|      lead = replyText.slice(fenceLine, fenceLine);
no unsettled cap|stream cap: a reply with no settled line past the unsettled limit holds, then shows the stored reply at its end|packages/mindstone-core/src/channels/approval.ts|    if (rest.length > STREAM_UNSETTLED_LIMIT) {|    if (rest.length > STREAM_UNSETTLED_LIMIT * 1000) {
no reshape cap|reshape cap: the reply is cut at the block past RESHAPE_LIMIT, with a note; the stream holds there and ends as stored|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (region.reshapes && reshapes >= RESHAPE_LIMIT) {|    if (region.reshapes && reshapes >= RESHAPE_LIMIT * 1000) {
empty lines before a next-line JSON decide it while streaming|a next-line block with empty lines before its JSON is never shown while streaming|packages/mindstone-core/src/channels/proposal-blocks.ts|            if (stream && bodyStart >= masked.length) { heldAt = openerStart; break; }|            if (stream && bodyStart < 0) { heldAt = openerStart; break; }
the shape needs an id again|the proposal's shape is its name and persona text; the validator also needs its id (PM ruling B6)|packages/mindstone-core/src/persona/create.ts|export const PERSONA_PROPOSAL_SHAPE_KEYS = { all: ["name"], oneOf|export const PERSONA_PROPOSAL_SHAPE_KEYS = { all: ["id", "name"], oneOf
the validator drops the id|the proposal's shape is its name and persona text; the validator also needs its id (PM ruling B6)|packages/mindstone-core/src/persona/create.ts|export const PERSONA_PROPOSAL_REQUIRED_KEYS = { all: ["id", "name"], oneOf|export const PERSONA_PROPOSAL_REQUIRED_KEYS = { all: ["name"], oneOf
any line after text is settled|an empty list marker (*) after text continues the paragraph: an opener indented under it is read as text, on both paths|packages/mindstone-core/src/channels/proposal-blocks.ts|const SETTLED_AFTER_TEXT = /^(?:\p{L}{PIPE}\d+(?![\d.)]){PIPE}[{PIPE}("'#])/u;|const SETTLED_AFTER_TEXT = /^\S/u;
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("{NL}", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("{NL}", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then broken+=("${name} (text not found once)"); continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qF "FAIL ${expect}:" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Persona proposal block mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Persona proposal block mutation check passed: all ${killed} mutants killed by name."
