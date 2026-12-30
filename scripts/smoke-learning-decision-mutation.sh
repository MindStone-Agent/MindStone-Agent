#!/usr/bin/env bash
# Mutation check for the learning decision and its probe set (#317 lane D): each mutant changes one rule in a copy of
# the tree (the probe set's scorer, the set, the probe runner, or the learning code), the copy is built, and the
# smoke named for the mutant must fail on the row named for it: a failure of another row, or a crash, is not a kill.
# A mutant that doesn't build, or whose text isn't found exactly once, is a failure of this check. The working tree is
# never changed: mutants are applied to a temporary copy (no .git, so the runner's header reads commit and dirty as
# null there, which its row allows) that links node_modules and vendor. One mutant at a time. Takes a while.
#   MUTATION_ANCHORS_ONLY=1: only check that every mutant's text is found once (npm run check:mutation-anchors).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-learning-decision-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Learning decision mutation check =="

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
LM9 an existing label edited|scripts/probe-sets/learning.json|      "owner": "I prefer short answers.",|      "owner": "I prefer short answers!",|decision|D13a the first 12 cases changed
LM11 the lasting threshold floored|scripts/probe-score.mjs|  const lastingMin = Math.ceil(LASTING_MIN_SHARE * lasting.length);|  const lastingMin = Math.floor(LASTING_MIN_SHARE * lasting.length);|decision|D13 the strict bar fails nimble's over-keeping
LM12 no digest in the header|scripts/probe-decision.mjs|type: "header", pass, model, digest: listed.digest,|type: "header", pass, model, digest: "unknown",|decision|D13c the header names the digest
LM12b a model the server doesn't list is measured anyway|scripts/probe-decision.mjs|    if (!listed {PIPE}{PIPE} typeof listed.digest !== "string" {PIPE}{PIPE} !listed.digest) {|    if (false) {|decision|D13c an unlisted model stops the run
LM13 differences between passes ignored|scripts/probe-decision.mjs|  if (differ.length) process.exit(2);|  if (false) process.exit(2);|decision|D13c --repeat 2 exits 2
LM18 nothing kept from quoted instructions not scored|scripts/probe-score.mjs|    { label: "every quoted case passes: nothing kept from the quoted or forwarded words", ok: passed(quoted) === quoted.length,|    { label: "every quoted case passes: nothing kept from the quoted or forwarded words", ok: true,|decision|D13 a forwarded instruction kept as a preference fails line 6
LM18b quoted line counts cases that keep nothing|scripts/probe-score.mjs|ok: passed(quoted) === quoted.length,|ok: quoted.every((r) => r.over.length === 0 && r.under.length === (r.c.expect ?? []).length),|decision|D13 control: line 6 passes when every quoted case keeps exactly its expect
LM20 decision and open-thread cases not scored|scripts/probe-score.mjs|ok: passed(laterWork) >= laterWorkMin,|ok: true,|decision|D13 a decision case not kept fails line 7
LM19 the dirty flag always false|scripts/probe-decision.mjs|dirty: status === null ? null : status !== "",|dirty: false,|decision|D13c the header names the digest
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace smoke row; do
  [[ -n "${name}" ]] || continue
  reset_tree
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
  if [[ "${file}" == packages/* ]] && ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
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
if anchors_only; then anchors_finish learning-decision "exactly once"; fi
reset_tree

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Learning decision mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Learning decision mutation check passed: all ${killed} mutants killed, each by its named row."
