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
JSON on the opener's line isn't split off|q4 reply holds no part of the block|packages/mindstone-core/src/channels/approval.ts|  if (!withBody) return undefined;|  if (!withBody {PIPE}{PIPE} withBody.index >= 0) return undefined;
a fence that never closes isn't a block|q4 reply holds no part of the block|packages/mindstone-core/src/channels/approval.ts|    } else if (kind) {|    } else if (kind && bodyStart < 0) {
any text after the name opens a block|prose naming the fence in passing stays text|packages/mindstone-core/src/channels/approval.ts|-proposal)[ \\t]*(\\{[^\\n]*)$`, "i");|-proposal)[ \\t]*(\\S[^\\n]*)$`, "i");
a CR ends the opener's JSON|q4 with a CR or CRLF at the end|packages/mindstone-core/src/channels/approval.ts|-proposal)[ \\t]*(\\{[^\\n]*)$`, "i");|-proposal)[ \\t]*(\\{.*)$`, "i");
only three backticks with JSON on the line|four backticks or tildes with the JSON on the opener's line|packages/mindstone-core/src/channels/approval.ts|(?<![\`~])((?:\`{3,}{PIPE}~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-|(?<![\`~])((?:\`{3}(?!\`))(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-
no language word on a prose-line opener|uppercase and a language word on the opener, streamed|packages/mindstone-core/src/channels/approval.ts|(?<![\`~])((?:\`{3,}{PIPE}~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-|(?<![\`~])((?:\`{3,}{PIPE}~{3,})mindstone-
the stream shows an opener line with its JSON|q4 streamed: never shown, and shown is stored|packages/mindstone-core/src/channels/approval.ts|  if (withBody) return stripTrailingOpeners(withBody[1]!)|  if (withBody && withBody.length < 0) return stripTrailingOpeners(withBody[1]!)
the stream holds three backticks at most|four backticks or tildes with the JSON on the opener's line|packages/mindstone-core/src/channels/approval.ts|  return stripTrailingOpeners(partial.replace(/[ \t]*(?:`+{PIPE}~+)(?:|  return stripTrailingOpeners(partial.replace(/[ \t]*`{1,3}(?:
the stream's hold is lowercase only|uppercase and a language word on the opener, streamed|packages/mindstone-core/src/channels/approval.ts|[A-Za-z-]{0,40}[ \t\r]*$/, ""));|[a-z-]{0,40}[ \t\r]*$/, ""));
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
fence runs after the JSON stay on their own line|fence runs after the opener line's JSON don't open a code block|packages/mindstone-core/src/channels/approval.ts|  const fenceRun = /^[ \t]*(`{3,}{PIPE}~{3,})(?!|  const fenceRun = /^[ \t]*(`{3,}{PIPE}~{3,}){9}(?!
the indented opener isn't anchored|an indented line that only starts like the fence stays text|packages/mindstone-core/src/channels/approval.ts|mindstone-(?:${PROPOSAL_KINDS})-proposal[ \\t]*(?:\\{{PIPE}\\r?$))`, "i");|mindstone-(?:${PROPOSAL_KINDS})-proposal)`, "i");
a code-indented same-line opener is proposed|a 4-space indented example stays as written, no note|packages/mindstone-core/src/channels/approval.ts|  if (!lead.trim() && indentIsCode(lead)) return undefined;|  if (!lead.trim() && indentIsCode(lead) && lead.length < 0) return undefined;
a code-indented opener line is proposed|a 4-space indented example stays as written, no note|packages/mindstone-core/src/channels/approval.ts|width < listContent + 4 ? indent : "";|width < listContent + 4 ? indent : indent;
an unclosed block's JSON end isn't found|an unclosed block with multi-line JSON: the text after the JSON stays|packages/mindstone-core/src/channels/approval.ts|  if (end <= 0) return undefined;|  if (end <= 0 {PIPE}{PIPE} end > 0) return undefined;
the JSON's end inside a string brace|unterminated, a whole one-line body, prose after: recorded, the prose stays|packages/mindstone-core/src/channels/approval.ts|      if (depth === 0) return at + 1;|      if (depth === 0 && at < 0) return at + 1;
the stream shows a doubled opener's first half|a doubled opener never streams the first opener|packages/mindstone-core/src/channels/approval.ts|  return stripTrailingOpeners(partial.replace(|  return String(partial.replace(
the stream shows a doubled opener before the JSON's line ends|a doubled opener never streams the first opener|packages/mindstone-core/src/channels/approval.ts|  if (withBody) return stripTrailingOpeners(withBody[1]!)|  if (withBody) return String(withBody[1]!)
a part's indent is trimmed in the stream|an indented example at the start of the reply or of a part is never proposed|packages/mindstone-core/src/channels/approval.ts|        text = partStart(incoming);|        text = incoming.replace(/^\s+/, "");
a part's indent is trimmed when stored|an indented example at the start of the reply or of a part is never proposed|packages/mindstone-core/src/channels/approval.ts|  return text.trim() ? partStart(text).replace(/\s+$/, "") : "";|  return text.trim();
a short indent at a part's start is kept|a part starting with one to three spaces shows without them|packages/mindstone-core/src/channels/approval.ts|  return indentWidth(indent) >= 4 ? rest : rest.slice(indent.length);|  return rest;
a tripled opener keeps its first opener|a tripled opener is one block, never streamed|packages/mindstone-core/src/channels/approval.ts|  while (PROPOSAL_TRAILING_OPENER.test(out)) out = out.replace(PROPOSAL_TRAILING_OPENER, "");|  if (PROPOSAL_TRAILING_OPENER.test(out)) out = out.replace(PROPOSAL_TRAILING_OPENER, "");
a markdown example's inner fence closes it|a markdown example, then a real block: the real one is proposed and stripped|packages/mindstone-core/src/channels/approval.ts|      } else if (!kind && opensNestedFence(lines[j]!, marker)) depth += 1;|      } else if (!kind && opensNestedFence(lines[j]!, marker) && depth < 0) depth += 1;
the stream's markdown nesting is lost|a markdown example, then a real block: the real one is proposed and stripped|packages/mindstone-core/src/channels/approval.ts|        } else if (!kind && opensNestedFence(work[j]!, marker)) depth += 1;|        } else if (!kind && opensNestedFence(work[j]!, marker) && depth < 0) depth += 1;
a blockquoted same-line opener is proposed|a blockquoted block stays as text, no note|packages/mindstone-core/src/channels/approval.ts|  if (BLOCKQUOTE_ONLY.test(lead)) return undefined;|  if (BLOCKQUOTE_ONLY.test(lead) && lead.length < 0) return undefined;
a blockquoted opener line is read|a blockquoted block stays as text, no note|packages/mindstone-core/src/channels/approval.ts|  if (inline) return BLOCKQUOTE_ONLY.test(inline[1]!) ? undefined :|  if (inline) return BLOCKQUOTE_ONLY.test(inline[1]!) && inline.length < 0 ? undefined :
an inline closer without a brace|a line ending in ``` without a brace doesn't close a block|packages/mindstone-core/src/channels/approval.ts|{NL}    const closesInline = (text: string) => kind !== undefined && marker === "```" && /\}[ \t]*```|{NL}    const closesInline = (text: string) => kind !== undefined && marker === "```" && /\S[ \t]*```
a later code block's fence swallows the text between|an unclosed block, then a closed code block later: the text between stays|packages/mindstone-core/src/channels/approval.ts|      const split = unclosed {PIPE}{PIPE} close.test(lines[j]!) ? splitAtJsonEnd(|      const split = unclosed ? splitAtJsonEnd(
the stream lets a later code block swallow the text|an unclosed same-line block, then a markdown example, then a real block|packages/mindstone-core/src/channels/approval.ts|        const split = splitAtJsonEnd(work.slice(bodyStart, j), true);|        const split = j < 0 ? splitAtJsonEnd(work.slice(bodyStart, j), true) : undefined;
a doubled opener across lines isn't collapsed|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/approval.ts|    if (kind && bodyStart < lines.length && isProposalOpenerLine(lines[bodyStart]!)) {|    if (kind && bodyStart < 0 && isProposalOpenerLine(lines[bodyStart]!)) {
the stream settles inside a doubled opener|a doubled opener across lines is one block, and the text after it stays|packages/mindstone-core/src/channels/approval.ts|    let settleTo = open && i === droppedTo ? droppedFrom : i;|    let settleTo = i;
a list item's indented block is an example|a real block indented under a list item is proposed and stripped|packages/mindstone-core/src/channels/approval.ts|  return listContent >= 0 && width >= listContent && width < listContent + 4 ? indent : "";|  return "";
any indent under a list counts|a real block indented under a list item is proposed and stripped|packages/mindstone-core/src/channels/approval.ts|  return indentWidth(line) < listContent ? -1 : listContent;|  return listContent;
the stream forgets the list across settled text|a real block indented under a list item is proposed and stripped|packages/mindstone-core/src/channels/approval.ts|      this.#listContent = settled.listOut;|      this.#listContent = -1;
any indented close closes a proposal|an unclosed real block, then an indented example: the real one is proposed, the example stays|packages/mindstone-core/src/channels/approval.ts|{NL}    const close = new RegExp(`^${kind && indent ?|{NL}    const close = new RegExp(`^${kind ?
a sign-off makes a valid persona a mention|PM (b): the ticket's shape with a sign-off is proposed, the sign-off stays|packages/mindstone-core/src/channels/approval.ts|    if (!isCompletePersonaProposal(opener, rest.slice(0, end))) return undefined;|    return undefined;
any JSON with a sign-off is a block|PM (b): an illustrative same-line example stays as text, no note|packages/mindstone-core/src/channels/approval.ts|    return parsePersonaProposal(JSON.parse(json)) !== undefined;|    return JSON.parse(json) !== undefined;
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
