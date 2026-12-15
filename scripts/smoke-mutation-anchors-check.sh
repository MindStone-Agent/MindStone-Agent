#!/usr/bin/env bash
# npm run smoke:mutation-anchors-check (#610): the anchors check fails when it should, and passes when it should.
# It runs scripts/check-mutation-anchors.sh in a copy of the repo (node_modules and vendor linked, nothing built),
# with these cases:
#   C0  two clean suites (a heredoc table, teams-admin; bash calls, gateway-auth-compare): passes.
#   C1  a stale anchor planted in the heredoc suite: fails, naming that mutant.
#   C2  a stale anchor planted in the bash-call suite: fails, naming that mutant.
#   C3  the bash-call suite's FILE variable pointed at one that isn't set: fails, naming the suite and the variable.
#   C4  a suite without the mode: fails without running it.
#   C5  a suite that anchors on built output, with one built file removed: skips with a reason, and fails under CI=1.
#   C6  a heredoc suite whose list is emptied: fails (no mutant checked).
# The repo itself is never changed. Needs the tree built (C5 removes a built file in the copy only).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mutation-anchors-check-smoke.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Mutation anchors check smoke =="
fail() { echo "FAIL $1: $2"; echo "--- check output:"; cat "${WORK}/out.log"; exit 1; }

[[ -e packages/mindstone-core/dist/routing/setup-incomplete.js ]] || { echo "FAIL setup: build first (npm run build:mindstone)"; exit 1; }
COPY="${WORK}/repo"
rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${COPY}/"
ln -s "${PROJECT_ROOT}/node_modules" "${COPY}/node_modules"
ln -s "${PROJECT_ROOT}/vendor" "${COPY}/vendor"
HEREDOC="scripts/smoke-teams-admin-mutation.sh"
CALLS="scripts/smoke-gateway-auth-compare-mutation.sh"
BUILT="scripts/smoke-setup-incomplete-mutation.sh"
reset() { cp "${PROJECT_ROOT}/$1" "${COPY}/$1"; }
check() { (cd "${COPY}" && env -u CI "$@" ./scripts/check-mutation-anchors.sh "${SUITES[@]}") >"${WORK}/out.log" 2>&1; }
# plant FILE OLD NEW: OLD must occur exactly once in the copy's FILE.
plant() {
  FILE="${COPY}/$1" OLD="$2" NEW="$3" python3 - <<'PY'
import os, sys
path, old, new = os.environ["FILE"], os.environ["OLD"], os.environ["NEW"]
text = open(path).read()
if text.count(old) != 1: sys.exit(f"setup: {old!r} occurs {text.count(old)} times in {path}")
open(path, "w").write(text.replace(old, new))
PY
}

# C0: clean.
SUITES=("${HEREDOC}" "${CALLS}")
check || fail C0 "the clean suites didn't pass"
grep -q '^Mutation anchors check passed: 2 suites, ' "${WORK}/out.log" || fail C0 "no pass line for 2 suites"
echo "C0 ok: clean suites pass"

# C1: a stale anchor in the heredoc suite (the first mutant's text to find).
plant "${HEREDOC}" '|        const problems = teamsChannelConfigProblems(teamsSection);|' '|        const problems = teamsChannelConfigProblems(teamsSectionStale);|'
if check; then fail C1 "a stale heredoc anchor passed"; fi
grep -q '^FAIL teams-admin: STALE ANCHOR: PATCH check not run on channels.teams: ' "${WORK}/out.log" || fail C1 "the stale mutant isn't named"
grep -q '^Mutation anchors check failed: 1 of 2 suites.$' "${WORK}/out.log" || fail C1 "no failure line for 1 of 2"
reset "${HEREDOC}"
echo "C1 ok: a stale heredoc anchor fails, named"

# C2: a stale anchor in the bash-call suite (M2).
plant "${CALLS}" 'run_mutant M2 "secretsMatch(suppliedPassword, requirement.password)"' 'run_mutant M2 "secretsMatch(suppliedPasswordStale, requirement.password)"'
if check; then fail C2 "a stale bash-call anchor passed"; fi
grep -q '^FAIL gateway-auth-compare: STALE ANCHOR: M2: ' "${WORK}/out.log" || fail C2 "M2 isn't named"
reset "${CALLS}"
echo "C2 ok: a stale bash-call anchor fails, named"

# C3: the FILE variable can't be resolved.
plant "${CALLS}" 'FILE="packages/mindstone-core/src/security/gateway-auth.ts"' 'FILE="${GATEWAY_AUTH_SOURCE_NOT_SET}"'
if check; then fail C3 "an unresolvable FILE variable passed"; fi
grep -q '^FAIL gateway-auth-compare: exited [1-9][0-9]* without its own line: .*GATEWAY_AUTH_SOURCE_NOT_SET' "${WORK}/out.log" || fail C3 "the suite and the variable aren't named"
reset "${CALLS}"
echo "C3 ok: an unresolvable FILE variable fails, named"

# C4: a suite without the mode is refused and never run (it would leave a marker).
cat >"${COPY}/scripts/smoke-no-anchors-mode-mutation.sh" <<EOS
#!/usr/bin/env bash
touch "${WORK}/ran"
echo "Imaginary mutation check passed: all 1 mutants killed."
EOS
chmod +x "${COPY}/scripts/smoke-no-anchors-mode-mutation.sh"
SUITES=("${CALLS}" "scripts/smoke-no-anchors-mode-mutation.sh")
if check; then fail C4 "a suite without the mode passed"; fi
grep -q "^FAIL no-anchors-mode: doesn't support MUTATION_ANCHORS_ONLY" "${WORK}/out.log" || fail C4 "the suite isn't named as unsupported"
[[ ! -e "${WORK}/ran" ]] || fail C4 "the unsupported suite was run"
rm -f "${COPY}/scripts/smoke-no-anchors-mode-mutation.sh"
echo "C4 ok: a suite without the mode fails, unrun"

# C5: built output missing: a skip with a reason, a failure under CI=1.
SUITES=("${BUILT}")
check || fail C5 "the built-output suite didn't pass with its build"
grep -q '^ok: MUTATION ANCHORS setup-incomplete ' "${WORK}/out.log" || fail C5 "no ok line with the build"
rm "${COPY}/packages/mindstone-core/dist/routing/setup-incomplete.js"
check || fail C5 "a missing build failed without CI=1"
grep -q '^skipped: MUTATION ANCHORS setup-incomplete: SKIPPED, built output missing (packages/mindstone-core/dist/routing/setup-incomplete.js)' "${WORK}/out.log" || fail C5 "the skip doesn't say why"
grep -q '(1 skipped: no build)\.$' "${WORK}/out.log" || fail C5 "the pass line doesn't count the skip"
if check CI=1; then fail C5 "a missing build passed under CI=1"; fi
grep -q '^FAIL setup-incomplete: .*FAILED, built output missing' "${WORK}/out.log" || fail C5 "the CI=1 failure doesn't say why"
cp "${PROJECT_ROOT}/packages/mindstone-core/dist/routing/setup-incomplete.js" "${COPY}/packages/mindstone-core/dist/routing/setup-incomplete.js"
echo "C5 ok: a missing build skips locally and fails under CI=1"

# C6: no mutant checked.
SUITES=("${HEREDOC}")
FILE="${COPY}/${HEREDOC}" python3 - <<'PY'
import os, re
path = os.environ["FILE"]
text = open(path).read()
start = text.index("<<'EOT' || true\n") + len("<<'EOT' || true\n")
end = text.index("\nEOT\n", start)
open(path, "w").write(text[:start] + text[end + 1:])
PY
if check; then fail C6 "a suite with no mutants passed"; fi
grep -q '^FAIL teams-admin: .*FAILED, no mutant was checked' "${WORK}/out.log" || fail C6 "the empty list isn't named"
reset "${HEREDOC}"
echo "C6 ok: a suite with no mutant checked fails"

echo "Mutation anchors check smoke passed: 7 cases."
