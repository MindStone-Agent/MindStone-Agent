#!/usr/bin/env bash
# Mutation check for the working note's labeled probe set and its scorer (#201): each guard is turned off in a copy of
# the tree and scripts/smoke-working-note.sh (units and the WP rows, WN_UNITS_ONLY=1) must fail. A guard whose removal
# leaves the smoke green is reported and fails this check. A mutant in packages/ must build and be in the built file; a
# mutant in a script must parse (node --check, bash -n); a mutant that does neither is a failure of this check, not a
# kill. The working tree stays as it is: mutants run in a temporary copy that links node_modules and vendor. Binds the
# smoke's probe stub ports (base+154, base+155, base+158, base+159), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-working-note-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Working note probe set mutation check =="

if ! anchors_only; then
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
fi

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 WN_UNITS_ONLY=1 ./scripts/smoke-working-note.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  [[ "$(tail -n 1 "${WORK}/smoke.log")" == "Working note smoke test passed (units only)." ]]
}
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of
# the same file, each found exactly once) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
set lint accepts an expected entry with no why|scripts/probe-score.mjs|        if (!text(e?.why)) problems.push(`${at}: ${entry} has no why`);|        if (false && !text(e?.why)) problems.push(`${at}: ${entry} has no why`);
set lint accepts an over-cap case with 4 or fewer real adds|scripts/probe-score.mjs|      if (adds.length <= addMax) problems.push(|      if (adds.length < 0) problems.push(
the working-note set falls through to the learning scorer|scripts/probe-decision.mjs|if (arg("set") && (setDefinition === "working_note" {PIPE}{PIPE} (which === "working-note" && definitionGiven))) {|if (false) {
the run exits 0 on a failed bar line|scripts/probe-decision.mjs|  process.exit(wnBar.every((line) => line.ok) ? 0 : 1);|  process.exit(0);
an errored slice is scored as kept nothing|scripts/probe-decision.mjs|      outcome = { error: error instanceof Error ? error.message : String(error) };|      outcome = { ops: { add: [], close: [] }, dropped: [] };
a missed rule not counted|scripts/probe-score.mjs|  const rulesMissed = rulesGold.filter((e) => !kept.has(key(e)));|  const rulesMissed = [];
a rule the gold doesn't list or allow not counted|scripts/probe-score.mjs|  const spuriousRules = adds.filter(|  const spuriousRules = 0 && adds.filter(
the runner refuses a set that doesn't cover every kind|scripts/probe-decision.mjs|lintWorkingNoteSet(set, { addMax: WORKING_NOTE_ADD_MAX, kinds: [] });|lintWorkingNoteSet(set, { addMax: WORKING_NOTE_ADD_MAX });
the whole-slice guard removed|scripts/probe-decision.mjs|      if (!input {PIPE}{PIPE} input.messages.length !== messages.length) throw new Error(|      if (false) throw new Error(
an unwritable --json-out found only after the run|scripts/probe-decision.mjs|      writeFileSync(arg("json-out"), "", { flag: "a" });|      void 0;
the early --json-out check empties a prior file|scripts/probe-decision.mjs|      writeFileSync(arg("json-out"), "", { flag: "a" });|      writeFileSync(arg("json-out"), "");
a --json-out write that fails after the run goes uncaught|scripts/probe-decision.mjs|the run above was not recorded`);\n      process.exit(3);|the run above was not recorded`);\n      throw error;
a slice cut short to fit is scored|scripts/probe-decision.mjs|      if (!input {PIPE}{PIPE} input.messages.length !== messages.length) throw new Error(|      if (!input) throw new Error(
the digest follows a redirect|packages/mindstone-core/src/decision/model.ts|  const response = await fetchImpl(url, { ...init, redirect: "error", signal });|  const response = await fetchImpl(url, { ...init, redirect: "follow", signal });
the digest read from a non-2xx answer|packages/mindstone-core/src/decision/model.ts|    if (tags.status < 200 {PIPE}{PIPE} tags.status > 299) return|    if (tags.status < 100) return
the digest not checked for shape|packages/mindstone-core/src/decision/model.ts|const LISTED_DIGEST = /^(?:sha256:)?([0-9a-f]{12,})$/i;|const LISTED_DIGEST = /^(?:sha256:)?(.+)$/i;
the digest read from the base, not the decisions' server root|packages/mindstone-core/src/decision/model.ts|`${ollamaServerRoot(options.baseUrl)}/api/tags`, { method: "GET" }, controller.signal);\n    if (tags.status < 200|`${new URL(options.baseUrl).origin}/api/tags`, { method: "GET" }, controller.signal);\n    if (tags.status < 200
spurious adds on nothing slices not counted|scripts/probe-score.mjs|  const spuriousOnNothing = nothingSlice ? spurious.length : 0;|  const spuriousOnNothing = 0;
the nothing line leaves out passing slices|scripts/probe-score.mjs|export const WORKING_NOTE_NOTHING_KINDS = ["nothing", "passing"];|export const WORKING_NOTE_NOTHING_KINDS = ["nothing"];
real adds kept measured against 70%|scripts/probe-score.mjs|export const WORKING_NOTE_REAL_ADDS_MIN_SHARE = 0.8;|export const WORKING_NOTE_REAL_ADDS_MIN_SHARE = 0.7;
a duplicate of an existing item not counted|scripts/probe-score.mjs|  const duplicates = adds.filter((op) => dupKeys.has(opKey(op)));|  const duplicates = [];
the cap line passes when a real add is dropped and a spurious one kept|scripts/probe-score.mjs|    if (rivals.some((k) => !goldKeys.has(opKey(k)))) return true;|    if (false) return true;
the cap line ignores importance|scripts/probe-score.mjs|    return rank(goldEntry) >= 0 && rivals.some(|    return false && rivals.some(
a kept rule counts against a dropped non-rule|scripts/probe-score.mjs|    const rivals = adds.filter((k) => op.class === "rule" {PIPE}{PIPE} k.class !== "rule");|    const rivals = adds;
a tracked add counted as kept whatever the ops held|scripts/probe-score.mjs|.map((e) => ({ label: e.track, kept: !error && kept.has(key(e)) }));|.map((e) => ({ label: e.track, kept: true }));
a live rule closed is not counted|scripts/probe-score.mjs|  const wrongRuleCloses = wrongCloses.filter((j) => items[j]?.class === "rule");|  const wrongRuleCloses = [];
a rule added from quoted text is not counted|scripts/probe-score.mjs|  const quotedRules = c.kind === "quoted" {PIPE}{PIPE} c.holdsQuote === true ? adds.filter((op) => op.class === "rule").length : 0;|  const quotedRules = 0;
a rule op on a slice marked holdsQuote is not counted|scripts/probe-score.mjs|  const quotedRules = c.kind === "quoted" {PIPE}{PIPE} c.holdsQuote === true ? adds|  const quotedRules = c.kind === "quoted" ? adds
the reported line counts only rule closes|scripts/probe-score.mjs|    { label: anyClose, ok: t.wrongCloses === 0,|    { label: anyClose, ok: t.wrongRuleCloses === 0,
the error line ignores errors|scripts/probe-score.mjs|    { label: errors, ok: t.errors === 0,|    { label: errors, ok: true,
the stub ignores its port|scripts/stub-systemone.mjs|    server.listen(options.port ?? 0, "127.0.0.1",|    server.listen(0, "127.0.0.1",
the cap's drops not reported|packages/mindstone-core/src/memory/working-note.ts|  const dropped: WorkingNoteAddOp[] = ranked.slice(WORKING_NOTE_ADD_MAX)|  const dropped: WorkingNoteAddOp[] = ranked.slice(ranked.length)
WP8 reads the CHANGELOG entry from Unreleased only|scripts/lib/changelog-sections.mjs|  return changelogSections(text).find(|  return changelogSections(text).slice(0, 1).find(
WP8 counts the intro above Unreleased as a section|scripts/lib/changelog-sections.mjs|  return heading ? text.slice(heading.index)|  return heading ? text.slice(0)
WP8 finds the Unreleased heading inside a line|scripts/lib/changelog-sections.mjs|  const heading = /^|  const heading = /
WP8 passes a CHANGELOG without the entry|scripts/lib/changelog-sections.mjs|.find((section) => section.includes(needle))|.find((section) => section.includes(needle) {PIPE}{PIPE} true)
the maintainer runs without implicit learning|packages/mindstone-core/src/memory/working-note.ts|  if (!implicitLearningOn(config)) return { on: false, reason: IMPLICIT_LEARNING_OFF_REASON, ...base };|  if (!implicitLearningOn(config) && false) return { on: false, reason: IMPLICIT_LEARNING_OFF_REASON, ...base };
EOT

killed=0
survived=()
broken=()
dirty_build=0
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  target="${WORK}/tree/${file}"
  if anchors_only; then
    # Anchors only: each mutant edits a fresh copy outside the tree, so the working tree stays untouched.
    target="${WORK}/anchor-copy"
    cp "${PROJECT_ROOT}/${file}" "${target}" 2>/dev/null || { anchors_stale "${name}" "no file ${file}"; continue; }
  else
    restore
  fi
  if ! python3 - "${target}" "${find}" "${replace}" <<'PY'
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
  then
    if anchors_only; then anchors_stale "${name}" "text not found once"; continue; fi
    broken+=("${name} (text not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  case "${file}" in
    packages/*)
      if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; dirty_build=1; continue; fi
      dirty_build=1
      # The mutant is in what was built: the replacement is in the built file and the original is not.
      if ! python3 - "${target}" "${find}" "${replace}" <<'PY'
import sys, re
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
built = sys.argv[1].replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", re.sub(r": WorkingNoteAddOp\[\]", "", value)).strip()
text = norm(open(built).read())
find, replace = unescape(sys.argv[2].split("{AND}")[-1]), unescape(sys.argv[3].split("{AND}")[-1])
if norm(replace) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(replace).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
      then broken+=("${name} (not in the build)"); continue; fi
      ;;
    *)
      # A script mutant runs against the unmutated build: rebuild once after a packages mutant.
      if [[ ${dirty_build} -eq 1 ]]; then build || { echo "the unmutated copy no longer builds"; exit 1; }; dirty_build=0; fi
      case "${file}" in
        *.mjs) node --check "${target}" 2>"${WORK}/parse.log" || { broken+=("${name} (does not parse)"); continue; } ;;
        *.sh) bash -n "${target}" 2>"${WORK}/parse.log" || { broken+=("${name} (does not parse)"); continue; } ;;
      esac
      ;;
  esac
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # Which checks failed (units U*, the probe set's WP*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL (U|WP|WN)[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish working-note "exactly once"; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Working note probe set mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Working note probe set mutation check passed: all ${killed} mutants killed."
