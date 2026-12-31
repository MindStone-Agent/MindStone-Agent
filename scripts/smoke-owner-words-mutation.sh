#!/usr/bin/env bash
# Mutation check for the owner's own words in implicit learning (#317, owner-words.ts): each mutant changes one rule
# in a copy of the tree (ownerWordsForDecision, its use before the decision and the writer, the writer's rule about
# someone else's words, or the probe runner), the copy is built, and the smoke named for the mutant must fail on the
# row named for it: a failure of another row, or a crash, is not a kill.
# A mutant that doesn't build, or whose text isn't found exactly once, is a failure of this check. The working tree is
# never changed: mutants are applied to a temporary copy that links node_modules and vendor. One mutant at a time.
#   MUTATION_ANCHORS_ONLY=1: only check that every mutant's text is found once (npm run check:mutation-anchors).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-owner-words-mutation.XXXXXX")"
# A failing smoke keeps its logs here, so every mutant's go with the work folder.
export MINDSTONE_SMOKE_EVIDENCE_DIR="${WORK}/evidence"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Owner words mutation check =="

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

# smoke NAME: decision (smoke-decision.sh, which builds core itself) or memory-learning (smoke-memory-learning.sh).
smoke_script() {
  case "$1" in
    decision) echo "smoke-decision.sh|^PASS: decision models:" ;;
    memory-learning) echo "smoke-memory-learning.sh|^PASS: learning from the owner's turns:" ;;
    *) return 1 ;;
  esac
}
# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  local spec script pass_line
  spec="$(smoke_script "$1")" || return 2
  script="${spec%%|*}"
  pass_line="${spec#*|}"
  (cd "${WORK}/tree" && ./scripts/"${script}" >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -qE "${pass_line}" "${WORK}/smoke.log" || return 1
  return 0
}
reset_tree() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

if ! anchors_only; then
  build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
  for s in decision memory-learning; do
    if ! run_smoke "${s}"; then echo "the unmutated copy fails smoke ${s}:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
  done
  echo "unmutated copy: both smokes pass"
fi

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of the
# same file, each found exactly once) | replacement (the same number of {AND} parts) | smoke | the row that must
# fail (a regex over the smoke's output)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
OW6 the probe runner reads the raw message|scripts/probe-decision.mjs|      const words = ownerWordsForDecision(c.owner);|      const words = { ok: true, text: c.owner };|decision|D13d the runner asks nothing about a case of quoted lines only
OW8 the probe runner sends the raw message beside typed words|scripts/probe-decision.mjs|const st = memoryDecisionStateWithinLimits({ user: { id: "msg-0", text: words.text }, reply: { id: "reply-0", text: reply }|const st = memoryDecisionStateWithinLimits({ user: { id: "msg-0", text: c.owner }, reply: { id: "reply-0", text: reply }|decision|D13d the runner asks nothing about a case of quoted lines only
OW9 the probe runner's single message read raw|scripts/probe-decision.mjs|  const words = ownerWordsForDecision(arg("owner", ""));|  const words = { ok: true, text: arg("owner", "") };|decision|D13d the runner asks nothing about a case of quoted lines only
OW1 learning reads the raw message|packages/mindstone-gateway/src/memory-learning.ts|    const ownerWords = ownerWordsForDecision(turn.userEntry.text ?? "");|    const ownerWords = { ok: true, text: turn.userEntry.text ?? "" } as ReturnType<typeof ownerWordsForDecision>;|memory-learning|G17 a message of quotes only asks nothing
OW7 a quoted line reaches the decision beside typed words|packages/mindstone-gateway/src/memory-learning.ts|    const userText = ownerWords.text;|    const userText = turn.userEntry.text ?? "";|memory-learning|G17b a quoted line never reaches the decision or the writer
OW2 an unparsed file block read as typed words|packages/mindstone-gateway/src/owner-words.ts|  if (!quotable.ok) return { ok: false, reason: "file_context_unparsed" };|  if (!quotable.ok) return { ok: true, text: message };|memory-learning|U23 two file blocks
OW3 no typed words read as typed words|packages/mindstone-gateway/src/owner-words.ts|  return text ? { ok: true, text } : { ok: false, reason: "no_typed_words" };|  return { ok: true, text };|memory-learning|U22 a message of quotes only
OW4 the attachment notes kept|packages/mindstone-gateway/src/owner-words.ts|  const quotable = quotableOwnerText(message, { standIns: AGENT_SAVE_STAND_INS });|  const quotable = quotableOwnerText(message);|memory-learning|U24 the gateway's note for an attached image
OW5 the writer not told about someone else's words|packages/mindstone-core/src/memory/learning.ts|    `${NOT_SOMEONE_ELSES} Record nothing from it; if only someone else's words state it, answer with exactly NONE.`,\n||memory-learning|U1 the writer leaves someone else's words out
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace smoke row; do
  [[ -n "${name}" ]] || continue
  reset_tree
  # The last mutant was a package's: its build is still in dist, so build the restored sources before this one runs.
  if [[ "${built_mutant:-0}" == 1 ]] && ! anchors_only && [[ "${file}" != packages/* ]]; then
    build || { echo "the restored copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
    built_mutant=0
  fi
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    sys.exit("the find and replace parts differ in number")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if [[ "${file}" == packages/* ]]; then
    built_mutant=1
    if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  fi
  if run_smoke "${smoke}"; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qE "^FAIL .*${row}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} by ${row} ($(grep -m1 -E "^FAIL .*${row}" "${WORK}/smoke.log" | cut -c1-160))"
  else
    broken+=("${name} (not killed by its row: $(grep -m1 -E '^FAIL|Error' "${WORK}/smoke.log" | cut -c1-160))")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish owner-words "exactly once"; fi
reset_tree

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Owner words mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Owner words mutation check passed: all ${killed} mutants killed, each by its named row."
