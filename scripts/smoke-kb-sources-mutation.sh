#!/usr/bin/env bash
# Mutation check for a knowledge base's source staleness (#479): each guarantee scripts/smoke-kb-sources.sh checks in
# its rows S1 to S4 is broken in a copy of the tree, the copy is built, and the smoke must fail on the row named for that
# mutant (its first FAIL line must contain the mutant's expected text). A mutant that leaves the smoke green, or that
# fails some other check first, fails this check. Every mutant must build, and every file it changes must pass
# node --check once built: a mutant that doesn't compile or parse is a failure of this check, never a kill. The working
# tree is never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's
# stub port (base+22), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-kb-sources-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== KB external sources mutation check =="

anchors_only || bash -n scripts/smoke-kb-sources.sh || { echo "the smoke itself does not parse (bash -n)"; exit 1; }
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-kb-sources.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^KB external sources smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"


# name (the guarantee it breaks) | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement |
# the FAIL text that must kill it (the smoke's first failure must contain it: a failure of some other check is not a kill)
# A mutant of more than one edit in its file separates them with {ALSO}, in the text to find and in its replacement
# alike; each edit's text must be found exactly once. "{NEWFILE}" as the text to find makes the file, which must not
# exist yet, with the replacement as its text.
#
# A URL source's staleness is load.ts's rule `now - fetchedAt > refreshMs`, read from the fetch time sources.ts stores
# at ingest. Q1 to Q4 break the rule, Q5 the stored time, Q6 the folder rule beside it. Q3a and Q3b are the same
# mutant, a fixed budget in place of refreshMs, at two values: one under 30 s fails S2b, one between 30 s and 120 s
# fails S2c, and one at 120 s or more would fail S2.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
Q1 a URL source past its refreshMs reads stale|packages/mindstone-core/src/knowledgebase/load.ts|        if (now - fetchedAt > source.refreshMs) state = "stale";|        if (now - fetchedAt > source.refreshMs && false) state = "stale";|FAIL S2: url:guide must read stale, got indexed
Q2 a URL source just ingested reads indexed|packages/mindstone-core/src/knowledgebase/load.ts|        if (now - fetchedAt > source.refreshMs) state = "stale";|        if (now - fetchedAt >= 0) state = "stale";|FAIL S1: nothing should be stale immediately after ingest
Q3a staleness uses the source's refreshMs, not a fixed budget (10 s)|packages/mindstone-core/src/knowledgebase/load.ts|        if (now - fetchedAt > source.refreshMs) state = "stale";|        if (now - fetchedAt > 10000) state = "stale";|FAIL S2b: url:guide must read indexed, got stale
Q3b staleness uses the source's refreshMs, not a fixed budget (100 s)|packages/mindstone-core/src/knowledgebase/load.ts|        if (now - fetchedAt > source.refreshMs) state = "stale";|        if (now - fetchedAt > 100000) state = "stale";|FAIL S2c: url:guide must read indexed, got stale
Q4 staleness is measured from the stored fetch time|packages/mindstone-core/src/knowledgebase/load.ts|        const fetchedAt = entries[0]?.fetchedAt ? Date.parse(entries[0].fetchedAt) : 0;|        const fetchedAt = 0;|FAIL S1: nothing should be stale immediately after ingest
Q5 an ingest stores the URL's fetch time|packages/mindstone-core/src/knowledgebase/sources.ts|    fetchedAt: now,\n||FAIL S1: nothing should be stale immediately after ingest
Q6 a folder file changed after its ingest reads stale|packages/mindstone-core/src/knowledgebase/load.ts|        else if (statSync(origin).mtimeMs >|        else if (false && statSync(origin).mtimeMs >|FAIL S3: folder mtime bump must show stale, got indexed
EOT
# The files {NEWFILE} mutants make, from the list itself: each is removed before every mutant and at the end.
NEW_FILES=()
while IFS='|' read -r _ new_file new_find _; do
  [[ "${new_find}" == "{NEWFILE}" ]] && NEW_FILES+=("${new_file}")
done <<<"${MUTANTS}"
remove_new_files() {
  local new_file
  for new_file in ${NEW_FILES[@]+"${NEW_FILES[@]}"}; do rm -f "${WORK}/tree/${new_file}"; done
}
killed=0
ran=0
survived=()
broken=()
wrong=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  # MUTANT_FILTER (a regular expression): run only the mutants whose names match it.
  if ! anchors_only && [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then continue; fi
  ran=$((ran + 1))
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  # Every file a mutant adds is removed: the rsync above puts back changed files, never removes added ones.
  remove_new_files
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import os, sys
path = sys.argv[1]
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
if sys.argv[2] == "{NEWFILE}":
    if os.path.exists(path):
        sys.exit(f"{path} exists already")
    open(path, "w").write(unescape(sys.argv[3]))
    sys.exit(0)
finds, replaces = sys.argv[2].split("{ALSO}"), sys.argv[3].split("{ALSO}")
if len(finds) != len(replaces):
    sys.exit(f"{len(finds)} texts to find and {len(replaces)} replacements")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  built="${WORK}/tree/$(printf '%s' "${file}" | sed 's#/src/#/dist/#; s#\.ts$#.js#')"
  # The built file parses: a mutant that breaks the syntax is never counted as a kill.
  if ! node --check "${built}" 2>"${WORK}/check.log"; then broken+=("${name} (node --check fails on ${built#"${WORK}/tree/"})"); tail -3 "${WORK}/check.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${built}" "${find}" "${replace}" <<'PY'
import os, sys, re
built = sys.argv[1]
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
# A new file: its build is there (its text is TypeScript, not what the build writes).
if sys.argv[2] == "{NEWFILE}":
    sys.exit(0 if os.path.exists(built) else f"{built} was not built")
# The build drops TypeScript's non-null "!" and keeps the rest of these lines as written.
norm = lambda value: re.sub(r"\s+", " ", value.replace("!)", ")")).strip()
text = norm(open(built).read())
for find, replace in zip(map(unescape, sys.argv[2].split("{ALSO}")), map(unescape, sys.argv[3].split("{ALSO}"))):
    if norm(replace) not in text:
        sys.exit(f"the mutant is not in {built}: {replace}")
    if text.count(norm(find)) > norm(replace).count(norm(find)):
        sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif [[ -z "${expect}" ]] || ! grep -m1 -E '^FAIL' "${WORK}/smoke.log" | grep -qF -- "${expect}"; then
    # The smoke failed, but not on the check this mutant is for (or its first failure isn't that check): not a kill.
    wrong+=("${name}: wanted \"${expect}\", first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)")
    echo "WRONG CHECK: ${name} (first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  else
    killed=$((killed + 1))
    echo "killed: ${name} ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish kb-sources "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
remove_new_files
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "KB external sources mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "KB external sources mutation check passed: all ${killed} mutants killed."
