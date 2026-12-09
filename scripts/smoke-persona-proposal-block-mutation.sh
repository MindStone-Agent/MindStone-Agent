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
an unclosed block runs to the end (no D6)|an unclosed block with multi-line JSON: the text after the JSON stays|packages/mindstone-core/src/channels/proposal-blocks.ts|          let cut = Boolean(after && tail.trim() && (open {PIPE}{PIPE}|          let cut = Boolean(after && tail.trim() && tail.length < 0 && (open {PIPE}{PIPE}
any JSON has the proposal's shape|PM (b) refined: a same-line JSON without the proposal's shape stays as text|packages/mindstone-core/src/channels/proposal-blocks.ts|    return hasPersonaProposalShape(JSON.parse(json));|    return JSON.parse(json) !== undefined;
a doubled opener across lines isn't dropped (D5)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|          if (OPENER_LINE.test(masked.slice(le + 1, nextEnd))) {|          if (OPENER_LINE.test(masked.slice(le + 1, nextEnd)) && le < 0) {
a doubled opener inside a fence isn't skipped (D5)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (!OPENER_LINE.test(line)) return at;|    if (!OPENER_LINE.test(line) {PIPE}{PIPE} at >= 0) return at;
a tripled opener keeps its first opener|a tripled opener is one block, never streamed|packages/mindstone-core/src/channels/proposal-blocks.ts|-proposal)+[ \\t]*$`, "i");|-proposal)[ \\t]*$`, "i");
the stream shows an unclosed real fence|unterminated, a whole one-line body, prose after: recorded, the prose stays|packages/mindstone-core/src/channels/proposal-blocks.ts|      if (stream && open && fence.end >= masked.length) { heldAt = fence.start; break; }|      if (stream && open && fence.end < 0) { heldAt = fence.start; break; }
a leading byte-order mark shifts the offsets|the classifier reads a leading byte-order mark at the right offsets|packages/mindstone-core/src/channels/proposal-blocks.ts|  const shift = source.startsWith("\uFEFF") ? 1 : 0;|  const shift = 0;
the stream shows the ticket's shape before its JSON ends|q4 with a CR or CRLF at the end|packages/mindstone-core/src/channels/proposal-blocks.ts|          if (!after) { heldAt = openerStart; break; }{NL}          const json|          if (!after) { heldAt = -1; break; }{NL}          const json
a part's indent is trimmed when stored|an indented example at the start of the reply or of a part is never proposed|packages/mindstone-core/src/channels/approval.ts|  return text.trim() ? partStart(text).trimEnd() : "";|  return text.trim();
indented code isn't an example|an indented code line with words before the opener is never proposed|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (token.type === "codeIndented") {|    if (token.type === "codeIndented" && start < 0) {
HTML blocks are examples again|HTML blocks are read as the text they are shown as (PM ruling): a block after <details> is proposed (H1)|packages/mindstone-core/src/channels/proposal-blocks.ts|      // Shown as literal text (PM ruling): read as text, but not a place a stream can settle in.|      codeRanges.push([start, end]);
a quote's lazy line is quoted (no D8)|D8: a same-line block on a quote's lazy line is read at the quote's parent level (Q1)|packages/mindstone-core/src/channels/proposal-blocks.ts|  return QUOTED_LINE.test(text.slice(lineStart(text, at), at + 1));|  return QUOTED_LINE.test(text.slice(lineStart(text, at), at + 1)) {PIPE}{PIPE} at >= 0;
a stray fence-only line is left (D7)|a closing fence indented four spaces under an unindented opener leaves no stray fence|packages/mindstone-core/src/channels/proposal-blocks.ts|  return { end: beforeBreak(next), words: false, tookFence: true };|  return { end: beforeBreak(le), words: false, tookFence: false };
words after the JSON always make a persona's text|PM (b) refined: a same-line JSON with the proposal's shape is a block even when it doesn't validate|packages/mindstone-core/src/channels/proposal-blocks.ts|  return kind === "persona" ? personaShaped(json) : !words;|  return kind === "persona" ? personaShaped(json) && !words : !words;
D4 with words skips the shape (B2)|ruling (b) on D4 with words: a fence's info-line JSON without the shape, words after, is text, no note (B2, B3)|packages/mindstone-core/src/channels/proposal-blocks.ts|        if (!textFormIsBlock(fence.kind, json, true)) {|        if (!textFormIsBlock(fence.kind, json, true) && json === "") {
an unterminated same-line persona block runs to the end (B4)|a same-line { that never closes is text, not a block swallowing the rest of the reply (B4)|packages/mindstone-core/src/channels/proposal-blocks.ts|          // A JSON that never ends has no shape: a persona's is text (B4); another kind's runs to the end.{NL}          if (kind === "persona") { cursor = afterOpener; continue; }|          // (mutated)
no space after the backticks (SP1)|a space after the backticks: the ticket's same-line shape is still a block (SP1)|packages/mindstone-core/src/channels/proposal-blocks.ts|const NAME = `[ \\t]*(?:|const NAME = `(?:
the stream shows a partial opener with a space after the backticks (SP1)|a space after the backticks: the ticket's same-line shape is still a block (SP1)|packages/mindstone-core/src/channels/approval.ts|(?:`{3,}{PIPE}~{3,})[ \t]*(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-(?:memory|(?:`{3,}{PIPE}~{3,})(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-(?:memory
a byte-order mark line is settled (C3)|a byte-order mark line mid-reply is never a settled line (read on its own, the mark would be dropped)|packages/mindstone-core/src/channels/proposal-blocks.ts|/^[^ \t\r\n\uFEFF]/.test(line)|/^[^ \t\r\n]/.test(line)
a top-level list item isn't settled|a long list mentioning the fence name streams as it goes (the stream settles at each top-level item)|packages/mindstone-core/src/channels/proposal-blocks.ts|      (parsed.topItemStarts.has(start) {PIPE}{PIPE}|      (start < 0 {PIPE}{PIPE}
empty lines before a next-line JSON decide it while streaming|a next-line block with empty lines before its JSON is never shown while streaming|packages/mindstone-core/src/channels/proposal-blocks.ts|            if (stream && bodyStart >= masked.length) { heldAt = openerStart; break; }|            if (stream && bodyStart < 0) { heldAt = openerStart; break; }
the shape needs an id again|the proposal's shape is its name and persona text; the validator also needs its id (PM ruling B6)|packages/mindstone-core/src/persona/create.ts|export const PERSONA_PROPOSAL_SHAPE_KEYS = { all: ["name"], oneOf|export const PERSONA_PROPOSAL_SHAPE_KEYS = { all: ["id", "name"], oneOf
the validator drops the id|the proposal's shape is its name and persona text; the validator also needs its id (PM ruling B6)|packages/mindstone-core/src/persona/create.ts|export const PERSONA_PROPOSAL_REQUIRED_KEYS = { all: ["id", "name"], oneOf|export const PERSONA_PROPOSAL_REQUIRED_KEYS = { all: ["name"], oneOf
a later code block's fence keeps the text inside the block (D6)|an unclosed block, then a closed code block later: the text between stays|packages/mindstone-core/src/channels/proposal-blocks.ts|(open {PIPE}{PIPE} /(?:^{PIPE}[\r\n])[ \t]{0,3}(?:`{3,}{PIPE}~{3,})/.test(tail)));|(open));
a lone carriage return doesn't start a line for D6|lone carriage returns: a block whose JSON ends before a later fence ends there (D6), and the text between stays|packages/mindstone-core/src/channels/proposal-blocks.ts|/(?:^{PIPE}[\r\n])[ \t]{0,3}(?:`{3,}{PIPE}~{3,})/.test(tail)|/(?:^{PIPE}\n)[ \t]{0,3}(?:`{3,}{PIPE}~{3,})/.test(tail)
the stream shows a partial line after a quoted fence raw|a quoted fence, then a real fence on the next line: the stream never shows the real one|packages/mindstone-core/src/channels/proposal-blocks.ts|      if (!closed && end >= textEnd && quoteDepth === 0 && listDepth === 0) openOrdinaryFence = true;|      if (!closed && end >= textEnd) openOrdinaryFence = true;
a closed code block pairs rightly whatever it holds (D7)|D7: a closing line whose code block holds a fence of its own kind is the block's close, even when that code block also holds an example of the other fence (rule (b))|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (opened?.closed && !opened.pairsWrongly) return|  if (opened?.closed) return
a wrapped example of the other fence keeps CommonMark's pairing (the old D7)|PM rule (b), the other direction: a fence-only line left after a block's JSON never opens a code block that pairs wrongly (D7 with an example and a fence of its own kind)|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (opened?.closed && !opened.pairsWrongly) return|  if (opened?.closed && (!opened.pairsWrongly {PIPE}{PIPE} /~{3,}mindstone-/i.test(text.slice(opened.start, opened.end)))) return
D7 takes a closing line before a code block that holds only code|D7x2: a same-line block, then a bare code block holding only code: CommonMark's reading stands|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (opened?.closed && !opened.pairsWrongly) return|  if (opened?.closed && false) return
a wrapper needn't be closed (D7)|D7: a longer closing line is the block's close when the code block it would open never closes|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (opened?.closed && !opened.pairsWrongly) return|  if (opened && !opened.pairsWrongly) return
a code block holding a block of its own kind pairs rightly (D7)|D7f: a same-line block's closing fence, then a later code block: the fence closes the block, the code block stays code|packages/mindstone-core/src/channels/proposal-blocks.ts|      const pairsWrongly = !content.trim() {PIPE}{PIPE} opensOwnKind(source.slice(start, openerEnd), content);|      const pairsWrongly = !content.trim();
an empty code block pairs rightly (D7)|D7x3: a next-line block's closing line, then a bare code block: the line closes the block (CommonMark would pair it into an empty code block)|packages/mindstone-core/src/channels/proposal-blocks.ts|      const pairsWrongly = !content.trim() {PIPE}{PIPE} opensOwnKind(source.slice(start, openerEnd), content);|      const pairsWrongly = opensOwnKind(source.slice(start, openerEnd), content);
a line that already closed the block doesn't stop D7|D7: after a line that already closed the block, a fence-only line is CommonMark's, even when its code block holds another fence|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (/(?:`{3,}{PIPE}~{3,})/.test(rest.slice(0, runs))) return|  if (/(?:`{3,}{PIPE}~{3,})/.test(rest.slice(0, runs)) && runs < 0) return
a D3 block after a block's JSON is taken as its close (D7)|D7: a bare fence that opens a block of its own (D3, its kind on its next line) after a block's JSON is that block, not the first one's close|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (parsed.fences.some((fence) => fence.kind && lineStart(text, fence.start) === le + 1)) return|  if (parsed.fences.some((fence) => fence.kind && lineStart(text, fence.start) === le + 1) && le < 0) return
a whole-line cut leaves its line break (rule b)|PM rule (b) over a corpus: 1,500 replies of block forms, examples and prose at block edges, stored and streamed|packages/mindstone-core/src/channels/proposal-blocks.ts|  const breakLength = le >= text.length ? 0 : text[le] === "\r" && text[le + 1] === "\n" ? 2 : 1;|  const breakLength = 0;
a region that runs into the next line takes its line break|PM rule (b) over a corpus: 1,500 replies of block forms, examples and prose at block edges, stored and streamed|packages/mindstone-core/src/channels/proposal-blocks.ts|  while (regionEnd > whole.start && /[\r\n]/.test(text[regionEnd - 1]!)) regionEnd -= 1;|  while (regionEnd < 0) regionEnd -= 1;
the stream settles on a held block's line|a block on a list item's line that later lines change: the stream never settles on that line, and ends as stored|packages/mindstone-core/src/channels/proposal-blocks.ts|  const limit = heldAt >= 0 ? lineStart(masked, heldAt) : masked.length + 1;|  const limit = heldAt >= 0 ? heldAt + 1 : masked.length + 1;
a line in a container is settled|a long ````-fenced example with a proposal deep inside streams as code (the stream keeps the fence's opening lines)|packages/mindstone-core/src/channels/proposal-blocks.ts| && !inRanges(parsed.containerRanges, start)))| && start >= 0))
any line after text is settled|an empty list marker (*) after text continues the paragraph: an opener indented under it is read as text, on both paths|packages/mindstone-core/src/channels/proposal-blocks.ts|const SETTLED_AFTER_TEXT = /^(?:\p{L}{PIPE}\d+(?![\d.)]){PIPE}[{PIPE}("'#`~])/u;|const SETTLED_AFTER_TEXT = /^\S/u;
the precheck finds a fence name everywhere|a reply with no proposal fence name is returned as written, unparsed (the common case)|packages/mindstone-core/src/channels/proposal-blocks.ts|export const ANY_PROPOSAL_NAME = new RegExp(`mindstone-(?:${PROPOSAL_KINDS})-proposal`, "i");|export const ANY_PROPOSAL_NAME = /(?:)/;
the stream parses lines with no fence name|the review's three hold shapes stream as they go: a long quote, a fenced block in a list item, a long nested list|packages/mindstone-core/src/channels/approval.ts|      if (!ANY_PROPOSAL_NAME.test(rest)) {|      if (!ANY_PROPOSAL_NAME.test(rest) && Number.isNaN(rest.length)) {
the stream shows a bare fence line before its next line says D3|D3: a bare fence whose first line is the kind is a block|packages/mindstone-core/src/channels/approval.ts|        if (end === complete.length && /^[ \t]*(?:`{3,}{PIPE}~{3,})[ \t]*$/.test(rest.slice(last))) return|        if (false) return
no parse budget|fail safe: a fence name after more unsettled text than the parse budget allows (a 1,800-item sub-list): nothing proposed, the rest as written, the note|packages/mindstone-core/src/channels/proposal-blocks.ts|const PARSE_BUDGET = 6 * CLASSIFY_LIMIT;|const PARSE_BUDGET = 1e12;
a window is taken as read with a block held at its end|a block held at the end of a read's first window (its JSON on the next line) is read with that line, not taken as read|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (!more && !read.held && !read.openOrdinaryFence && !read.endsWithCut) {|    if (!more && !read.openOrdinaryFence && !read.endsWithCut) {
the stream reuses its last read whatever the new lines hold|a block that arrives after lines the stream carried over from its last read is read, never shown|packages/mindstone-core/src/channels/approval.ts|        if (!/[`~{]{PIPE}(?:^{PIPE}[\r\n])(?:[^ \t\r\n]{PIPE}[ \t]*(?:=+{PIPE}-+)[ \t]*(?:[\r\n]{PIPE}$))/.test(added) && !ANY_PROPOSAL_NAME.test(added)) {|        if (added.length >= 0) {
a proposal name mentioned inside a code line is a fence of its own kind (N1)|D7: a proposal name mentioned inside a code line isn't a fence of its own kind; CommonMark's reading stands (N1, N1b)|packages/mindstone-core/src/channels/proposal-blocks.ts|-proposal(?![A-Za-z0-9_-])[ \\t]*(?:\\{{PIPE}\\r?$)`, "gi");|-proposal`, "gi");
no D9|D9: a proposal fence indented under a list item with its JSON back at the margin is a block: a card, the note, and the rest of the reply rendered normally (PM ruling)|packages/mindstone-core/src/channels/proposal-blocks.ts|      const margin = open && !fence.withJson ? marginJson(|      const margin = open && !fence.withJson && open !== open ? marginJson(
D9 across an empty line|D9: a proposal fence indented under a list item with its JSON back at the margin is a block: a card, the note, and the rest of the reply rendered normally (PM ruling)|packages/mindstone-core/src/channels/proposal-blocks.ts|masked.slice(lineEnd(masked, fence.start), jsonStart))) return undefined;|masked.slice(lineEnd(masked, fence.start), jsonStart).slice(0, 0))) return undefined;
D9 with the JSON still in the list|D9: a proposal fence indented under a list item with its JSON back at the margin is a block: a card, the note, and the rest of the reply rendered normally (PM ruling)|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (inRanges(parsed.listRanges, jsonStart)) return undefined;|  if (inRanges(parsed.listRanges, jsonStart) && jsonStart < 0) return undefined;
no D6 for a closing line that opens the next code block|D6: a proposal fence left open, whose closing line opens the next code block, ends at its JSON; the prose, quote and code after it read as written|packages/mindstone-core/src/channels/proposal-blocks.ts|            cut = Boolean(later?.closed && !later.pairsWrongly);|            cut = false;
the stream decides D6's closing line before its code block closes|D6: a proposal fence left open, whose closing line opens the next code block, ends at its JSON; the prose, quote and code after it read as written|packages/mindstone-core/src/channels/proposal-blocks.ts|            if (stream && later && !later.closed && later.end >= rest.length) { heldAt = fence.start; break; }|            if (stream && later && !later.closed && later.end >= rest.length && later.end < 0) { heldAt = fence.start; break; }
no paragraph break after a line before the block|a block between two top-level paragraphs leaves a paragraph break: two paragraphs, as with the block (PM ruling)|packages/mindstone-core/src/channels/proposal-blocks.ts|    return put([ls, end, nl]);|    return put([ls, end, ""]);
no paragraph break after text on the block's line|D7x1: a same-line block closed on its own line, then a bare code block: CommonMark's reading stands|packages/mindstone-core/src/channels/proposal-blocks.ts|    return put([keptEnd, textAfter ? afterAt : lineEndNoCr, textAfter ? `${nl}${nl}` : nl]);|    return put([keptEnd, textAfter ? afterAt : lineEndNoCr, textAfter ? nl : ""]);
a block in a list leaves an empty line|a block in a tight list item leaves a hard line break: the item's lines stay apart and the list stays tight (PM ruling)|packages/mindstone-core/src/channels/proposal-blocks.ts|      return [ls, end, "", previousStart + previousLine.length];|      return [ls, end, "\n"];
a block in a list leaves no break|a block in a tight list item leaves a hard line break: the item's lines stay apart and the list stays tight (PM ruling)|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (inList) {|    if (inList && ls < 0) {
the break is always a line feed|CRLF: a block's closing line leaves the line break whole, on both paths|packages/mindstone-core/src/channels/proposal-blocks.ts|  const nl = known {PIPE}{PIPE} "\n";|  const nl = "\n";
the stream guesses a line ending it hasn't seen|CRLF: a block's closing line leaves the line break whole, on both paths|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (!cut && stream) {|    if (!cut && stream && region.start < 0) {
the stream stops settling after 2,000 unsettled characters|a long code block or quote, then prose, then a block: the text after the block streams before the reply ends (the stream keeps settling after 2,000 unsettled characters)|packages/mindstone-core/src/channels/approval.ts|rest.length <= STREAM_SETTLE_TRY_LIMIT && rest.trim()|rest.length <= STREAM_UNSETTLED_LIMIT && rest.trim()
no unsettled hold|stream cap: a fence name in more unsettled text than a read may parse holds the stream, which says so; the stored reply is exact and shown at the end|packages/mindstone-core/src/channels/approval.ts|      if (rest.length > STREAM_UNSETTLED_LIMIT) return this.#hold();|      if (rest.length > STREAM_UNSETTLED_LIMIT * 1000) return this.#hold();
the filter never reports a hold (no reply_held)|stream cap: a fence name in more unsettled text than a read may parse holds the stream, which says so; the stored reply is exact and shown at the end|packages/mindstone-core/src/channels/approval.ts|    return this.#capped {PIPE}{PIPE} this.#readResult.held === true;|    return false;
no reshape cap|reshape cap: the reply is cut at the block past RESHAPE_LIMIT, with a note; the stream holds there and ends as stored|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (reshapes >= RESHAPE_LIMIT) {|    if (reshapes >= RESHAPE_LIMIT * 1000) {
no classify limit|fail safe: a fence name past CLASSIFY_LIMIT: nothing proposed, the rest shown as written, the owner's note|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (text.length > CLASSIFY_LIMIT) end = completeLinesEnd(text, CLASSIFY_LIMIT);|  if (text.length > CLASSIFY_LIMIT * 100) end = completeLinesEnd(text, CLASSIFY_LIMIT);
no deep-nesting guard|fail safe: a fence name after deep nesting (a quote 40 deep): nothing proposed, the rest shown as written, the note|packages/mindstone-core/src/channels/proposal-blocks.ts|const DEEP_NESTING = /^[ \t]{0,3}>(?:[ \t]{0,4}>){32}|const DEEP_NESTING = /^[ \t]{0,3}>(?:[ \t]{0,4}>){3200}
a fence name past the readable part is read|fail safe: a fence name past CLASSIFY_LIMIT: nothing proposed, the rest shown as written, the owner's note|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (read.stoppedAt !== undefined {PIPE}{PIPE} ANY_PROPOSAL_NAME.test(tail)) {|  if (read.stoppedAt !== undefined) {
more re-parses per read|fail safe: five blocks with no settled line between (a sub-list): the rest shown as written, the note|packages/mindstone-core/src/channels/proposal-blocks.ts|const READ_RESHAPES = 4;|const READ_RESHAPES = 40;
the cut's line break is shown again when the next line arrives|a block cut with its lines at the end of what has arrived: the line break after it isn't shown again when the next line comes|packages/mindstone-core/src/channels/approval.ts|${read.endsWithCut ? "" : separator}|${separator}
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
