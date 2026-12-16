#!/usr/bin/env bash
# npm run check:mutation-anchors (#610): every mutant in every scripts/smoke-*-mutation.sh still finds its text.
#
# Each suite is run with MUTATION_ANCHORS_ONLY=1 (scripts/lib/mutation-anchors.sh): it builds nothing and runs no smoke,
# applies each mutant's edits to a scratch copy through its own parsing and in its own order, names every anchor that
# doesn't match by its own rule, and ends with one line, "MUTATION ANCHORS <suite> (<rule>): ...". Every rule wants an
# exact count: "exactly once"; install-ports' first occurrence, which must occur exactly once; the Nth occurrence where a
# suite names one, with the recorded total; setup-incomplete's text after its anchor, each counted exactly. So a new
# duplicate of an anchor fails here even where the suite's own run would quietly change a different line.
# This check fails when any suite:
#   - doesn't support the mode. Its text is checked first (a line that sources scripts/lib/mutation-anchors.sh and one
#     that calls anchors_finish, neither a comment), so a suite without the mode is never run in full by mistake; after
#     that, the suite's own line, which only that library prints, is the proof it ran in the mode;
#   - names a stale anchor (with how many times it was found, where the suite says), or a file that isn't there;
#   - exits non-zero or stops before its own line (a variable it can't resolve, a crash of the suite or of the anchors
#     helper, each named as such), or takes over 5 minutes (MUTATION_ANCHORS_TIMEOUT, in seconds);
#   - checks no mutant;
#   - changes the working tree (git status, the diff, an untracked file's content, or a built file in any dist folder,
#     which git ignores), in a git work tree.
# Suites that anchor on built output need a build first. Without one they report SKIPPED; under CI=1 or
# MUTATION_ANCHORS_REQUIRE_DIST=1 a missing build fails instead. Nothing is skipped without a line saying so.
# Residual: only scripts/smoke-*-mutation.sh are found by default. A mutation harness named any other way is not
# checked unless it is named on the command line.
#
# Usage: scripts/check-mutation-anchors.sh [suite ...]   (default: every scripts/smoke-*-mutation.sh)
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
LIMIT_SECONDS="${MUTATION_ANCHORS_TIMEOUT:-300}"
LOG="$(mktemp "${TMPDIR:-/tmp}/mutation-anchors-check.XXXXXX")"
trap 'rm -f "${LOG}"' EXIT

suites=("$@")
if [[ ${#suites[@]} -eq 0 ]]; then
  while IFS= read -r suite; do suites+=("${suite}"); done < <(ls scripts/smoke-*-mutation.sh 2>/dev/null | sort)
fi
if [[ ${#suites[@]} -eq 0 ]]; then echo "Mutation anchors check failed: no suite found."; exit 1; fi

# The working tree as git sees it: status (untracked files listed one by one), the diff, each untracked file's hash,
# and the hash of every dist folder in the tree (git ignores them, packages/*/dist and vendor/pi/packages/*/dist alike,
# so a suite that changes built output would otherwise go unseen).
in_git=0
git rev-parse --is-inside-work-tree >/dev/null 2>&1 && in_git=1
tree_state() {
  [[ ${in_git} -eq 1 ]] || return 0
  git status --porcelain --untracked-files=all
  echo "diff $(git diff --no-ext-diff --binary | shasum | cut -c1-40)"
  git ls-files -z --others --exclude-standard | while IFS= read -r -d '' f; do echo "untracked $(shasum <"${f}" | cut -c1-40) ${f}"; done
  # find hands shasum each path as one argument (no shell splitting), so a built file whose name has a space is
  # hashed whole, and nothing is silenced: a file shasum cannot read leaves its line out, which changes the digest.
  local dists=() d
  while IFS= read -r -d '' d; do dists+=("${d}"); done \
    < <(find . \( -name node_modules -o -name .git \) -prune -o -type d -name dist -prune -print0)
  if [[ ${#dists[@]} -gt 0 ]]; then
    echo "dist $(find "${dists[@]}" -type f -exec shasum {} + | shasum | cut -c1-40)"
  fi
}

echo "== Mutation anchors check (${#suites[@]} suites) =="
[[ ${in_git} -eq 1 ]] || echo "note: not a git work tree, so a suite that changes files here can't be seen"
failed=0
skipped=0
mutants=0
for suite in "${suites[@]}"; do
  name="$(basename "${suite}" .sh)"
  name="${name#smoke-}"
  name="${name%-mutation}"
  if [[ ! -f "${suite}" ]]; then echo "FAIL ${name}: no such suite (${suite})"; failed=$((failed + 1)); continue; fi
  if ! grep -qE '^[[:space:]]*(source|\.)[[:space:]].*lib/mutation-anchors\.sh' "${suite}" || ! grep -qE '^[^#]*\banchors_finish\b' "${suite}"; then
    echo "FAIL ${name}: doesn't support MUTATION_ANCHORS_ONLY (it must source scripts/lib/mutation-anchors.sh and end with anchors_finish)"
    failed=$((failed + 1))
    continue
  fi
  before="$(tree_state)"
  # perl's alarm is the timeout (macOS has no timeout(1)); the suite's own exit code is kept.
  MUTATION_ANCHORS_ONLY=1 perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "${LIMIT_SECONDS}" bash "${suite}" >"${LOG}" 2>&1
  rc=$?
  after="$(tree_state)"
  own="$(grep -E "^MUTATION ANCHORS ${name}( |:)" "${LOG}" | tail -1)"
  crash="$(grep -m1 '^MUTATION ANCHORS HELPER CRASHED: ' "${LOG}")"
  if [[ "${before}" != "${after}" ]]; then
    echo "FAIL ${name}: changed the working tree in anchors-only mode: $(diff <(printf '%s\n' "${before}") <(printf '%s\n' "${after}") | grep -E '^[<>]' | head -3 | tr '\n' ' ' | cut -c1-300)"
    failed=$((failed + 1))
  elif [[ ${rc} -eq 142 ]]; then
    echo "FAIL ${name}: took over ${LIMIT_SECONDS} s in anchors-only mode"
    failed=$((failed + 1))
  elif [[ -n "${crash}" ]]; then
    echo "FAIL ${name}: the anchors helper crashed (exit ${rc}): ${crash#MUTATION ANCHORS HELPER CRASHED: }"
    failed=$((failed + 1))
  elif [[ -z "${own}" ]]; then
    echo "FAIL ${name}: exited ${rc} without its own line: $(grep -v '^$' "${LOG}" | tail -2 | tr '\n' ' ' | cut -c1-300)"
    failed=$((failed + 1))
  elif [[ ${rc} -ne 0 ]]; then
    # A suite that counts in its own code says how many times it found the text on the line before (stderr), as
    # "occurs N times" or "found N times"; that phrase alone is carried onto the stale line, so the rest of the line
    # (a path, cut at 200 characters) is left out.
    awk -v name="${name}" '
      /^STALE ANCHOR: / {
        line = $0
        if (line !~ /[0-9]+ times/ && prev ~ /[0-9]+ times/ && prev !~ /^STALE ANCHOR: / && match(prev, /[a-z]+ [0-9]+ times/))
          line = line " (" substr(prev, RSTART, RLENGTH) ")"
        print "FAIL " name ": " line
      }
      { prev = $0 }' "${LOG}"
    echo "FAIL ${name}: ${own}"
    failed=$((failed + 1))
  elif [[ "${own}" == *": SKIPPED, "* ]]; then
    echo "skipped: ${own}"
    skipped=$((skipped + 1))
  elif [[ "${own}" =~ :\ ([0-9]+)\ mutants,\ all\ match$ ]]; then
    mutants=$((mutants + BASH_REMATCH[1]))
    echo "ok: ${own}"
  else
    echo "FAIL ${name}: exited 0 with an own line that isn't a pass: ${own}"
    failed=$((failed + 1))
  fi
done

if [[ ${failed} -gt 0 ]]; then
  echo "Mutation anchors check failed: ${failed} of ${#suites[@]} suites."
  exit 1
fi
note=""
[[ ${skipped} -eq 0 ]] || note=" (${skipped} skipped: no build)"
echo "Mutation anchors check passed: ${#suites[@]} suites, ${mutants} mutants, every anchor matches${note}."
