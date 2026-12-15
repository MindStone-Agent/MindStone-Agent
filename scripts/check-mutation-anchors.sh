#!/usr/bin/env bash
# npm run check:mutation-anchors (#610): every mutant in every scripts/smoke-*-mutation.sh still finds its text.
#
# Each suite is run with MUTATION_ANCHORS_ONLY=1 (scripts/lib/mutation-anchors.sh): it builds nothing and runs no smoke,
# applies each mutant's edits to a scratch copy through its own parsing and in its own order, names every anchor that
# doesn't match by its own rule ("exactly once", or install-ports' "first occurrence"), and ends with one line,
# "MUTATION ANCHORS <suite> (<rule>): ...". This check fails when any suite:
#   - doesn't support the mode (checked in its text first, so a suite without it is never run in full by mistake);
#   - names a stale anchor, or a file that isn't there;
#   - exits non-zero or stops before its own line (a variable it can't resolve, a crash), or takes over 5 minutes;
#   - checks no mutant.
# Suites that anchor on built output need a build first. Without one they report SKIPPED; under CI=1 or
# MUTATION_ANCHORS_REQUIRE_DIST=1 a missing build fails instead. Nothing is skipped without a line saying so.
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

echo "== Mutation anchors check (${#suites[@]} suites) =="
failed=0
skipped=0
mutants=0
for suite in "${suites[@]}"; do
  name="$(basename "${suite}" .sh)"
  name="${name#smoke-}"
  name="${name%-mutation}"
  if [[ ! -f "${suite}" ]]; then echo "FAIL ${name}: no such suite (${suite})"; failed=$((failed + 1)); continue; fi
  if ! grep -q 'lib/mutation-anchors.sh' "${suite}" || ! grep -q 'anchors_finish' "${suite}"; then
    echo "FAIL ${name}: doesn't support MUTATION_ANCHORS_ONLY (it must source scripts/lib/mutation-anchors.sh and end with anchors_finish)"
    failed=$((failed + 1))
    continue
  fi
  # perl's alarm is the timeout (macOS has no timeout(1)); the suite's own exit code is kept.
  MUTATION_ANCHORS_ONLY=1 perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "${LIMIT_SECONDS}" bash "${suite}" >"${LOG}" 2>&1
  rc=$?
  own="$(grep -E "^MUTATION ANCHORS ${name}( |:)" "${LOG}" | tail -1)"
  if [[ ${rc} -eq 142 ]]; then
    echo "FAIL ${name}: took over ${LIMIT_SECONDS} s in anchors-only mode"
    failed=$((failed + 1))
  elif [[ -z "${own}" ]]; then
    echo "FAIL ${name}: exited ${rc} without its own line: $(grep -v '^$' "${LOG}" | tail -2 | tr '\n' ' ' | cut -c1-300)"
    failed=$((failed + 1))
  elif [[ ${rc} -ne 0 ]]; then
    grep -E '^STALE ANCHOR: ' "${LOG}" | sed "s/^/FAIL ${name}: /"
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
