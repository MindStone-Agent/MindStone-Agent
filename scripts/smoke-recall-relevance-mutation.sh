#!/usr/bin/env bash
# Mutation check for what the recall check's measurements let doctor and the docs say (#199 part 1, the drift docs):
# each mutant puts a model recommendation back, or drops a measured row's digest, in a copy of the tree; the copy is
# built and scripts/smoke-recall-relevance.sh must fail (its rows G1, G9 and U10). Every mutant must build (one that
# doesn't is a failure of this check, not a kill). The working tree is not changed: mutants are built in a temporary
# copy that links node_modules and vendor. Binds the smoke's port (base+95), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-recall-relevance-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Recall relevance mutation check =="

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
  (cd "${WORK}/tree" && RC_SKIP_BUILD=1 ./scripts/smoke-recall-relevance.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Recall relevance smoke test passed.$" "${WORK}/smoke.log"
}
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/docs/" "${WORK}/tree/docs/"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
doctor recommends nimble for the recall check again (off)|packages/mindstone-core/src/doctor/doctor.ts|so none is recommended (docs/refactor/MEMORY_STRATEGY.md, \"Recall check\")";|so use nimble if you turn it on";
doctor says a model came closest (on)|packages/mindstone-core/src/doctor/doctor.ts|const unmeasured = "; no decision model and framing has passed its probe set on the measured tags (|const unmeasured = "; nimble with the useful framing came closest (
the doc recommends nimble again|docs/refactor/MEMORY_STRATEGY.md|so the check stays opt-in and off, and no model is recommended for it.|so the check stays opt-in and off. If the check is turned on, use nimble.
a measured row without its digest|docs/refactor/MEMORY_STRATEGY.md|{PIPE} tev1 {PIPE} `7954dce22bc6` {PIPE} useful {PIPE}|{PIPE} tev1 {PIPE} {PIPE} useful {PIPE}
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  restore
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, find, replace = sys.argv[1], unescape(sys.argv[2]), unescape(sys.argv[3])
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built (a .ts file's build), or in the file itself (a doc).
  if ! python3 - "${WORK}/tree/${file}" "${replace}" <<'PY'
import sys, re
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
src = sys.argv[1]
built = src.replace("/src/", "/dist/").replace(".ts", ".js") if src.endswith(".ts") else src
norm = lambda value: re.sub(r"\s+", " ", value).strip()
if norm(unescape(sys.argv[2])) not in norm(open(built).read()):
    sys.exit(f"the mutant is not in {built}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    echo "killed: ${name} [$(grep -oE '^FAIL [UG][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish recall-relevance "exactly once"; fi
restore

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Recall relevance mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Recall relevance mutation check passed: all ${killed} mutants killed."
