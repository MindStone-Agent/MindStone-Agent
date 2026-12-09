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
a part's indent is trimmed when stored|an indented example at the start of the reply or of a part is never proposed|packages/mindstone-core/src/channels/approval.ts|  return text.trim() ? partStart(text).replace(/\s+$/, "") : "";|  return text.trim();
a short indent at a part's start is kept|a part starting with one to three spaces shows without them|packages/mindstone-core/src/channels/approval.ts|  return indentWidth(indent) >= 4 ? rest : rest.slice(indent.length);|  return rest;
a blockquoted fence is real|a blockquote with words before the opener is an example, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    const real = quoteDepth === 0;|    const real = quoteDepth >= 0;
indented code isn't an example|an indented code line with words before the opener is never proposed|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (token.type === "codeIndented" {PIPE}{PIPE} token.type === "htmlFlow") {|    if (token.type === "htmlFlow") {
a fence's info doesn't name its kind|two blocks: one recorded, neither shown|packages/mindstone-core/src/channels/proposal-blocks.ts|    const named = KIND_INFO.exec(info.trim())?.[1];|    const named = KIND_INFO.exec(info.trim() + "x")?.[1];
JSON on a fence's info line isn't read (D4)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    const withJson = KIND_INFO_WITH_JSON.exec(info.trim())?.[1];|    const withJson = KIND_INFO_WITH_JSON.exec(info.trim() + "x}")?.[2];
a bare fence with the kind on its first line isn't a block (D3)|D3: a bare fence whose first line is the kind is a block|packages/mindstone-core/src/channels/proposal-blocks.ts|    const kindOnNextLine = !info.trim() && contentStart < closeStart ?|    const kindOnNextLine = !info.trim() && contentStart < 0 ?
an unclosed block runs to the end (no D6)|an unclosed block with multi-line JSON: the text after the JSON stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    const cut = Boolean(after && tail.trim() && (open {PIPE}{PIPE}|    const cut = Boolean(after && tail.trim() && tail.length < 0 && (open {PIPE}{PIPE}
a later code block's fence keeps the text inside the block (D6)|an unclosed block, then a closed code block later: the text between stays|packages/mindstone-core/src/channels/proposal-blocks.ts|(open {PIPE}{PIPE} /(?:^{PIPE}\n)[ \t]{0,3}(?:`{3,}{PIPE}~{3,})/.test(tail)));|(open));
a closed code block's opener is taken as the block's close (D7)|D7: a fenced example right after a same-line block keeps its own fence|packages/mindstone-core/src/channels/proposal-blocks.ts|  if (opened?.closed) return { end: le, words: false };|  if (opened?.closed && le < 0) return { end: le, words: false };
a stray fence-only line is left (D7)|a closing fence indented four spaces under an unindented opener leaves no stray fence|packages/mindstone-core/src/channels/proposal-blocks.ts|  return { end: next, words: false };|  return { end: le, words: false };
words after the JSON always make it text|PM (b) refined: a same-line JSON with the proposal's shape is a block even when it doesn't validate|packages/mindstone-core/src/channels/proposal-blocks.ts|          if (after.words && !(kind === "persona" && personaShaped(json))) {|          if (after.words) {
any JSON has the proposal's shape|PM (b) refined: a same-line JSON without the proposal's shape stays as text|packages/mindstone-core/src/channels/proposal-blocks.ts|    return hasPersonaProposalShape(JSON.parse(json));|    return JSON.parse(json) !== undefined;
the shape's keys drift from the validator's|the proposal's shape is the validator's required keys|packages/mindstone-core/src/persona/create.ts|export const PERSONA_PROPOSAL_REQUIRED_KEYS = { all: ["id", "name"], oneOf: ["voice", "workingStyle"] } as const;|export const PERSONA_PROPOSAL_REQUIRED_KEYS = { all: ["id"], oneOf: ["voice", "workingStyle"] } as const;
a doubled opener across lines isn't dropped (D5)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|          if (OPENER_LINE.test(masked.slice(le + 1, nextEnd))) {|          if (OPENER_LINE.test(masked.slice(le + 1, nextEnd)) && le < 0) {
a doubled opener inside a fence isn't skipped (D5)|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/proposal-blocks.ts|    if (!OPENER_LINE.test(line)) return at;|    if (!OPENER_LINE.test(line) {PIPE}{PIPE} at >= 0) return at;
a tripled opener keeps its first opener|a tripled opener is one block, never streamed|packages/mindstone-core/src/channels/proposal-blocks.ts|  while (TRAILING_OPENER.test(out)) out = out.replace(TRAILING_OPENER, "");|  if (TRAILING_OPENER.test(out)) out = out.replace(TRAILING_OPENER, "");
the stream shows an unclosed real fence|unterminated, a whole one-line body, prose after: recorded, the prose stays|packages/mindstone-core/src/channels/proposal-blocks.ts|      if (stream && open && fence.end >= masked.length) { heldAt = fence.start; break; }|      if (stream && open && fence.end < 0) { heldAt = fence.start; break; }
the stream shows a partial line after a quoted fence raw|a quoted fence, then a real fence on the next line: the stream never shows the real one|packages/mindstone-core/src/channels/proposal-blocks.ts|      if (!closed && end >= textEnd && quoteDepth === 0 && listDepth === 0) openOrdinaryFence = true;|      if (!closed && end >= textEnd) openOrdinaryFence = true;
a leading byte-order mark shifts the offsets|the classifier reads a leading byte-order mark at the right offsets|packages/mindstone-core/src/channels/proposal-blocks.ts|  const shift = source.startsWith("\uFEFF") ? 1 : 0;|  const shift = 0;
the stream shows the ticket's shape before its JSON ends|q4 with a CR or CRLF at the end|packages/mindstone-core/src/channels/proposal-blocks.ts|          if (!after) { heldAt = openerStart; break; }{NL}          const json|          if (!after) { heldAt = -1; break; }{NL}          const json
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
