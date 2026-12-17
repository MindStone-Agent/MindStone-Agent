#!/usr/bin/env bash
# npm run smoke:mutation-anchors-check (#610): the anchors check fails when it should, and passes when it should.
# It runs scripts/check-mutation-anchors.sh in a copy of the repo (node_modules linked; vendor copied, so the copy's
# built folders are real ones), with these cases:
#   C0  two clean suites (a heredoc table, teams-admin; bash calls, gateway-auth-compare): passes.
#   C1  a stale anchor planted in the heredoc suite: fails, naming that mutant.
#   C2  a stale anchor planted in the bash-call suite: fails, naming that mutant.
#   C3  the bash-call suite's FILE variable pointed at one that isn't set: fails, naming the suite and the variable.
#   C4  a suite without the mode, and two with half of it (the library's source line, or anchors_finish) only in a
#       comment: each fails without being run.
#   C5  a suite that anchors on built output, with one built file removed: skips with a reason, and fails under CI=1.
#   C6  a heredoc suite whose list is emptied: fails (no mutant checked).
#   C7  a duplicate of an anchor in the source, for the heredoc suite and the bash-call suite: each fails, naming the
#       mutant and that the text was found 2 times.
#   C8  a duplicate for an Nth-occurrence suite (gateway-config-read), the first-occurrence suite (install-ports) and
#       the after-anchor suite (setup-incomplete, its anchor and its text): each fails, naming the mutants and the
#       counts; and an Nth call with its total taken off fails, named.
#   C9  a suite that runs past MUTATION_ANCHORS_TIMEOUT: fails, named as a timeout.
#   C10 a run_mutant with no edit before it, and an edit after the last run_mutant: each fails, named.
#   C11 the anchors helper crashing: fails, named as a crash, and its scratch folder is gone.
#   C12 a suite that changes the working tree, a tracked file, a built file under packages/*/dist, or a built file under
#       vendor/pi/packages/*/dist or whose name has a space (git ignores them all) (the copy made a git work tree): each
#       fails, named.
#   C13 a file already modified before the run, and an untracked file, that a suite edits in the run: each fails, named.
#   C14 the helper's own checks: an anchor whose matches overlap (aa in aaa) is ambiguous, and an Nth past the
#       recorded total is named.
#   C15 a failing suite's own EXIT trap still runs (the library's trap ends with set +e): TMPDIR holds nothing but
#       node-compile-cache afterwards.
#   C16 setup-incomplete's mutants script: a non-zero exit that isn't its stale code (3), from apply or from list, is a
#       helper crash, never a stale anchor.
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
rsync -a --exclude node_modules --exclude .git ./ "${COPY}/"
ln -s "${PROJECT_ROOT}/node_modules" "${COPY}/node_modules"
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
# Each half of the mode named only in a comment, the other half real: still refused, still unrun.
cat >"${COPY}/scripts/smoke-comment-source-mutation.sh" <<EOS
#!/usr/bin/env bash
# source scripts/lib/mutation-anchors.sh (one day)
touch "${WORK}/ran"
[[ -z "\${NEVER:-}" ]] || anchors_finish comment-source "exactly once"
EOS
cat >"${COPY}/scripts/smoke-comment-finish-mutation.sh" <<EOS
#!/usr/bin/env bash
source "\$(dirname "\$0")/lib/mutation-anchors.sh"
touch "${WORK}/ran"
# anchors_finish comment-finish "exactly once" (one day)
EOS
for fake in comment-source comment-finish; do
  SUITES=("scripts/smoke-${fake}-mutation.sh")
  if check; then fail C4 "${fake}: a suite with half the mode only in a comment passed"; fi
  grep -q "^FAIL ${fake}: doesn't support MUTATION_ANCHORS_ONLY" "${WORK}/out.log" || fail C4 "${fake} isn't named as unsupported"
  [[ ! -e "${WORK}/ran" ]] || fail C4 "${fake} was run"
  rm -f "${COPY}/scripts/smoke-${fake}-mutation.sh"
done
echo "C4 ok: a suite without the mode fails, unrun, and so does one with either half of it only in a comment"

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

# duplicate FILE MARK TEXT: a comment line (MARK is the file's comment marker) holding TEXT at the end of the copy's FILE,
# so TEXT occurs once more there.
duplicate() { printf '\n%s %s\n' "$2" "$3" >>"${COPY}/$1"; }
GATEWAY_SRC="packages/mindstone-gateway/src/index.ts"
AUTH_SRC="packages/mindstone-core/src/security/gateway-auth.ts"
NTH="scripts/smoke-gateway-config-read-mutation.sh"
FIRST="scripts/smoke-install-ports-mutation.sh"

# C7: a duplicate anchor, for the heredoc suite (its own count) and the bash-call suite (the helper's "exactly once").
SUITES=("${HEREDOC}" "${CALLS}")
duplicate "${GATEWAY_SRC}" '//' '        const problems = teamsChannelConfigProblems(teamsSection);'
duplicate "${AUTH_SRC}" '//' 'secretsMatch(suppliedPassword, requirement.password)'
if check; then fail C7 "a duplicate anchor passed"; fi
grep -q '^FAIL teams-admin: STALE ANCHOR: PATCH check not run on channels.teams: text not found once (occurs 2 times)$' "${WORK}/out.log" || fail C7 "the heredoc mutant isn't named with its count"
grep -q '^FAIL gateway-auth-compare: STALE ANCHOR: M2: packages/mindstone-core/src/security/gateway-auth.ts: found 2 times, wanted exactly 1 (once): ' "${WORK}/out.log" || fail C7 "the bash-call mutant isn't named with its count"
grep -q '^Mutation anchors check failed: 2 of 2 suites.$' "${WORK}/out.log" || fail C7 "no failure line for 2 of 2"
reset "${GATEWAY_SRC}"
reset "${AUTH_SRC}"
echo "C7 ok: a duplicate anchor fails, named with its count, in a heredoc suite and a bash-call suite"

# C8: a duplicate for the Nth-occurrence rule (R2 and R2w want 2 in the file) and the first-occurrence rule.
SUITES=("${NTH}" "${FIRST}")
duplicate "${GATEWAY_SRC}" '//' '    config: loadedConfig.config.gateway?.auth,'
duplicate install-stack.sh '#' 'elif [[ "$((10#${answer}))" == "${other}" ]]; then'
if check; then fail C8 "a duplicate Nth or first anchor passed"; fi
grep -q '^FAIL gateway-config-read: STALE ANCHOR: R2: packages/mindstone-gateway/src/index.ts: found 3 times, wanted exactly 2 (occurrence 1 of 2): ' "${WORK}/out.log" || fail C8 "R2 isn't named with its count"
grep -q '^FAIL gateway-config-read: STALE ANCHOR: R2w: packages/mindstone-gateway/src/index.ts: found 3 times, wanted exactly 2 (occurrence 2 of 2): ' "${WORK}/out.log" || fail C8 "R2w isn't named with its count"
grep -q '^FAIL install-ports: STALE ANCHOR: c-other-port-accepted: .*/install-stack.sh: found 2 times, wanted exactly 1 (first): ' "${WORK}/out.log" || fail C8 "the first-occurrence mutant isn't named with its count"
grep -q '^Mutation anchors check failed: 2 of 2 suites.$' "${WORK}/out.log" || fail C8 "no failure line for 2 of 2"
reset "${GATEWAY_SRC}"
reset install-stack.sh
# An Nth call with its recorded total taken off.
SUITES=("${NTH}")
plant "${NTH}" "'    config: loadedConfig.config?.gateway?.auth,' 1 2" "'    config: loadedConfig.config?.gateway?.auth,' 1"
if check; then fail C8 "an Nth call with no total passed"; fi
grep -q '^FAIL gateway-config-read: STALE ANCHOR: R2: packages/mindstone-gateway/src/index.ts: found 2 times, wanted occurrence 1 with no total recorded beside it: ' "${WORK}/out.log" || fail C8 "the call with no total isn't named"
reset "${NTH}"
# setup-incomplete (in the build): a second copy of an anchor, and of a mutant's text just after its anchor.
SUITES=("${BUILT}")
DOCTOR_JS="packages/mindstone-core/dist/doctor/doctor.js"
duplicate "${DOCTOR_JS}" '//' 'is not a routing mode'
plant "${DOCTOR_JS}" 'isSetupIncomplete(config)' 'isSetupIncomplete(config)/* Fix: ${SETUP_INCOMPLETE_FIX} */'
if check; then fail C8 "a duplicate in the build passed"; fi
grep -q '^FAIL setup-incomplete: STALE ANCHOR: doctor-invalid-mode-no-fix: mutant doctor-invalid-mode-no-fix: its anchor is in the build 2 times, wanted exactly 1: ' "${WORK}/out.log" || fail C8 "the duplicate anchor in the build isn't named"
grep -q '^FAIL setup-incomplete: STALE ANCHOR: doctor-no-fix: mutant doctor-no-fix: its text is in the build 2 times within 3000 characters after the anchor, wanted exactly 1: ' "${WORK}/out.log" || fail C8 "the duplicate text after the anchor isn't named"
reset "${DOCTOR_JS}"
echo "C8 ok: a duplicate fails for the Nth, first and after-anchor rules, named with the counts, and so does an Nth call with no total"

# C9: a suite that runs past the time limit.
SUITES=("${CALLS}")
plant "${CALLS}" 'source "${SCRIPT_DIR}/lib/mutation-anchors.sh"' 'source "${SCRIPT_DIR}/lib/mutation-anchors.sh"; sleep 3'
if check MUTATION_ANCHORS_TIMEOUT=1; then fail C9 "a suite past the time limit passed"; fi
grep -q '^FAIL gateway-auth-compare: took over 1 s in anchors-only mode$' "${WORK}/out.log" || fail C9 "the timeout isn't named"
reset "${CALLS}"
echo "C9 ok: a suite past the time limit fails, named as a timeout"

# C10: a run_mutant with no edit before it, and an edit after the last run_mutant.
LAST_MUTANT='run_mutant N5 "L array: the doctor says the config is not a JSON object"'
N5_OLD="'loadedConfig.error === CONFIG_NOT_AN_OBJECT ? \"Config is a JSON object\" : \"Config parses as JSON\"'"
SUITES=("${NTH}")
plant "${NTH}" "${LAST_MUTANT}" "${LAST_MUTANT}"$'\nrun_mutant NX "no edit"\nmutate "${DOCTOR}" '"${N5_OLD}"" 'false'"
if check; then fail C10 "a mutant with no edit, and an edit never run, passed"; fi
grep -q '^FAIL gateway-config-read: STALE ANCHOR: NX: no edit was made for it$' "${WORK}/out.log" || fail C10 "the mutant with no edit isn't named"
grep -q '^FAIL gateway-config-read: STALE ANCHOR: (edits after the last mutant): made but never run as a mutant$' "${WORK}/out.log" || fail C10 "the edit never run isn't named"
reset "${NTH}"
echo "C10 ok: a mutant with no edit, and an edit after the last mutant, each fail, named"

# C11: the helper crashes (an Nth it can't read as a number); its scratch folder is removed all the same.
mkdir -p "${WORK}/tmp"
plant "${NTH}" "${LAST_MUTANT}" "${LAST_MUTANT}"$'\nmutate "${DOCTOR}" '"${N5_OLD}"$' \'false\' x 2\nrun_mutant NC "crash"'
if check TMPDIR="${WORK}/tmp"; then fail C11 "a helper crash passed"; fi
grep -q '^FAIL gateway-config-read: the anchors helper crashed (exit 2): anchors_edit packages/mindstone-core/src/doctor/doctor.ts (nth:x:2) exited 1: .*ValueError' "${WORK}/out.log" || fail C11 "the crash isn't named as a crash"
if grep -q 'STALE ANCHOR' "${WORK}/out.log"; then fail C11 "the crash was reported as a stale anchor"; fi
if compgen -G "${WORK}/tmp/mutation-anchors.*" >/dev/null; then fail C11 "the helper's scratch folder was left behind: $(ls -d "${WORK}"/tmp/mutation-anchors.*)"; fi
reset "${NTH}"
echo "C11 ok: a helper crash fails, named as a crash, and leaves no scratch folder"

# C12: a suite that changes the working tree. The copy is made a git work tree (everything staged, nothing committed);
# a clean suite beside it still passes.
git -C "${COPY}" -c init.defaultBranch=main init -q
git -C "${COPY}" add -A
cat >"${COPY}/scripts/smoke-touches-tree-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
echo "a line no suite may write in anchors-only mode" >>README.md
anchors_ok
anchors_finish touches-tree "exactly once"
EOS
SUITES=("${CALLS}" "scripts/smoke-touches-tree-mutation.sh")
if check; then fail C12 "a suite that changes the working tree passed"; fi
grep -q '^ok: MUTATION ANCHORS gateway-auth-compare ' "${WORK}/out.log" || fail C12 "the clean suite didn't pass in the git work tree"
grep -q '^FAIL touches-tree: changed the working tree in anchors-only mode: .*README.md' "${WORK}/out.log" || fail C12 "the suite that changed the tree isn't named"
grep -q '^Mutation anchors check failed: 1 of 2 suites.$' "${WORK}/out.log" || fail C12 "no failure line for 1 of 2"
# A built file is git-ignored, so only the dist hash in tree_state can see a suite that changes it.
cat >"${COPY}/scripts/smoke-touches-dist-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
echo "// a line no suite may write in anchors-only mode" >>packages/mindstone-core/dist/routing/setup-incomplete.js
anchors_ok
anchors_finish touches-dist "exactly once"
EOS
SUITES=("scripts/smoke-touches-dist-mutation.sh")
if check; then fail C12 "a suite that changes a built file passed"; fi
grep -q '^FAIL touches-dist: changed the working tree in anchors-only mode: .*> dist ' "${WORK}/out.log" || fail C12 "the suite that changed a built file isn't named"
cp "${PROJECT_ROOT}/packages/mindstone-core/dist/routing/setup-incomplete.js" "${COPY}/packages/mindstone-core/dist/routing/setup-incomplete.js"
rm -f "${COPY}/scripts/smoke-touches-dist-mutation.sh"
# A built file under vendor/pi/packages is git-ignored as well, so the dist hash has to cover it too.
cat >"${COPY}/scripts/smoke-touches-vendor-dist-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
echo "// a line no suite may write in anchors-only mode" >vendor/pi/packages/coding-agent/dist/touched-by-suite.js
anchors_ok
anchors_finish touches-vendor-dist "exactly once"
EOS
SUITES=("scripts/smoke-touches-vendor-dist-mutation.sh")
if check; then fail C12 "a suite that changes a vendor built file passed"; fi
grep -q '^FAIL touches-vendor-dist: changed the working tree in anchors-only mode: .*> dist ' "${WORK}/out.log" || fail C12 "the suite that changed a vendor built file isn't named"
rm -f "${COPY}/vendor/pi/packages/coding-agent/dist/touched-by-suite.js" "${COPY}/scripts/smoke-touches-vendor-dist-mutation.sh"
# A built file whose name has a space is one path to shasum, not two words.
cat >"${COPY}/scripts/smoke-touches-space-dist-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
echo "// a line no suite may write in anchors-only mode" >"packages/mindstone-core/dist/has space.js"
anchors_ok
anchors_finish touches-space-dist "exactly once"
EOS
SUITES=("scripts/smoke-touches-space-dist-mutation.sh")
if check; then fail C12 "a suite that creates a built file with a space in its name passed"; fi
grep -q '^FAIL touches-space-dist: changed the working tree in anchors-only mode: .*> dist ' "${WORK}/out.log" || fail C12 "the suite that created a built file with a space in its name isn't named"
rm -f "${COPY}/packages/mindstone-core/dist/has space.js" "${COPY}/scripts/smoke-touches-space-dist-mutation.sh"
echo "C12 ok: a suite that changes the working tree, or a built file git ignores, fails, named"

# C13: files that are already not clean before the run: a tracked file modified in the copy, and an untracked file. The
# tree check compares before and after, so it must see an edit to either.
echo "a line modified before the run" >>"${COPY}/README.md"
printf 'untracked before the run\n' >"${COPY}/scripts/untracked-note.txt"
cat >"${COPY}/scripts/smoke-edits-dirty-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
echo "a line a suite writes into a file already modified" >>README.md
anchors_ok
anchors_finish edits-dirty "exactly once"
EOS
cat >"${COPY}/scripts/smoke-edits-untracked-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
echo "a line a suite writes into an untracked file" >>scripts/untracked-note.txt
anchors_ok
anchors_finish edits-untracked "exactly once"
EOS
SUITES=("scripts/smoke-edits-dirty-mutation.sh")
if check; then fail C13 "a suite that edits a file already modified before the run passed"; fi
grep -q '^FAIL edits-dirty: changed the working tree in anchors-only mode: .*> diff ' "${WORK}/out.log" || fail C13 "a file already modified before the run isn't seen"
SUITES=("scripts/smoke-edits-untracked-mutation.sh")
if check; then fail C13 "a suite that edits an untracked file passed"; fi
grep -q '^FAIL edits-untracked: changed the working tree in anchors-only mode: .*scripts/untracked-note.txt' "${WORK}/out.log" || fail C13 "an untracked file's content isn't seen"
reset README.md
rm -f "${COPY}/scripts/untracked-note.txt" "${COPY}/scripts/smoke-edits-dirty-mutation.sh" "${COPY}/scripts/smoke-edits-untracked-mutation.sh"
echo "C13 ok: a file already modified before the run, and an untracked file, fail when a suite edits them"

# C14: the helper's own checks on Nth-occurrence anchors: two matches that overlap are ambiguous, and an Nth past the
# recorded total is named. Each suite puts its text in its own temp folder, outside the working tree.
cat >"${COPY}/scripts/smoke-overlap-anchor-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
T="$(mktemp -d "${TMPDIR:-/tmp}/mutation-anchors-overlap.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
printf 'aaa\n' >"${T}/input.txt"
anchors_edit "${T}/input.txt" 'aa' 'b' nth:1:1
anchors_mutant "overlapping"
anchors_finish overlap-anchor "an Nth occurrence of OLD, which occurs exactly T times"
EOS
cat >"${COPY}/scripts/smoke-bounds-anchor-mutation.sh" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/lib/mutation-anchors.sh
T="$(mktemp -d "${TMPDIR:-/tmp}/mutation-anchors-bounds.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
printf 'a\nb\na\n' >"${T}/input.txt"
anchors_edit "${T}/input.txt" 'a' 'z' nth:3:2
anchors_mutant "out of range"
anchors_finish bounds-anchor "an Nth occurrence of OLD, which occurs exactly T times"
EOS
SUITES=("scripts/smoke-overlap-anchor-mutation.sh" "scripts/smoke-bounds-anchor-mutation.sh")
if check; then fail C14 "an anchor whose matches overlap, and an Nth past the total, passed"; fi
grep -q '^FAIL overlap-anchor: STALE ANCHOR: overlapping: .*found 1 times without overlap but 2 with it, so occurrence 1 is ambiguous' "${WORK}/out.log" || fail C14 "the overlapping anchor isn't named as ambiguous"
grep -q '^FAIL bounds-anchor: STALE ANCHOR: out of range: .*occurrence 3 asked of 2' "${WORK}/out.log" || fail C14 "the Nth past the recorded total isn't named"
grep -q '^Mutation anchors check failed: 2 of 2 suites.$' "${WORK}/out.log" || fail C14 "no failure line for 2 of 2"
rm -f "${COPY}/scripts/smoke-overlap-anchor-mutation.sh" "${COPY}/scripts/smoke-bounds-anchor-mutation.sh"
echo "C14 ok: an overlapping anchor is ambiguous, and an Nth past its total is named"

# C15: a failing suite's own EXIT trap still runs. install-ports makes its temp folder under TMPDIR and removes it in its
# own EXIT trap; with its anchor made stale the suite fails, and TMPDIR must be empty afterwards (node may leave its own
# compile cache there). Without set +e the library's trap ends at its (exit rc) and the folder is left behind.
mkdir -p "${WORK}/chain-tmp"
SUITES=("${FIRST}")
plant "${FIRST}" 'port_usable "${value}" || fail "Port ${value} on 127.0.0.1 is already in use (${explicit_via})' 'port_usable "${value}" || fail "Port ${value} is stale in this copy (${explicit_via})'
if check TMPDIR="${WORK}/chain-tmp"; then fail C15 "a stale install-ports anchor passed"; fi
grep -q '^FAIL install-ports: STALE ANCHOR: ' "${WORK}/out.log" || fail C15 "the stale anchor isn't named"
leftover="$(ls -A "${WORK}/chain-tmp" | grep -v '^node-compile-cache$' || true)"
[[ -z "${leftover}" ]] || fail C15 "a temp folder was left behind in TMPDIR after a failing suite: ${leftover}"
reset "${FIRST}"
echo "C15 ok: a failing suite's temp folder is removed, so TMPDIR holds nothing but node-compile-cache"

# C16: setup-incomplete's mutants script exits 3 for a stale anchor. Any other exit is a crash of that helper, named as a
# crash, not reported as a stale anchor.
SUITES=("${BUILT}")
plant scripts/smoke-setup-incomplete-mutants.py 'anchors = text.count(anchor)' 'anchors = text.count(anchor) + int("")'
if check; then fail C16 "a setup-incomplete helper crash passed"; fi
grep -q '^FAIL setup-incomplete: the anchors helper crashed (exit 2): scripts/smoke-setup-incomplete-mutants.py apply .* exited 1: .*ValueError' "${WORK}/out.log" || fail C16 "the setup-incomplete helper crash isn't named as a crash"
if grep -q 'STALE ANCHOR' "${WORK}/out.log"; then fail C16 "the setup-incomplete helper crash was reported as a stale anchor"; fi
reset scripts/smoke-setup-incomplete-mutants.py
# A list that printed every name and then failed is a crash too: its exit status is not discarded, so the run never
# goes on over the names it managed to print (apply still works, so nothing else would notice).
plant scripts/smoke-setup-incomplete-mutants.py $'    if cmd == "list":\n        print("\\n".join(MUTANTS))\n' $'    if cmd == "list":\n        print("\\n".join(MUTANTS))\n        sys.exit(1)\n'
if check; then fail C16 "a failing mutants list passed"; fi
grep -q '^FAIL setup-incomplete: the anchors helper crashed (exit 2): scripts/smoke-setup-incomplete-mutants.py list exited 1: ' "${WORK}/out.log" || fail C16 "the failing mutants list isn't named as a crash"
if grep -q 'STALE ANCHOR' "${WORK}/out.log"; then fail C16 "the failing mutants list was reported as a stale anchor"; fi
# The same failing list in a full run (no MUTATION_ANCHORS_ONLY) changes nothing: the status is ignored, as it always
# was, and the run goes on over the names it printed (a selection matching none is refused with the marker).
full_rc=0
full_out="$(cd "${COPY}" && env -u MUTATION_ANCHORS_ONLY MUTATION_SELFTEST=0 MUTANTS=no-such-mutant bash scripts/smoke-setup-incomplete-mutation.sh 2>&1)" || full_rc=$?
[[ ${full_rc} -eq 3 ]] || fail C16 "a failing list in a full run exited ${full_rc}, not 3 as before"
[[ "${full_out}" == *"ZERO MUTANTS matched MUTANTS='no-such-mutant'"* ]] || fail C16 "a failing list in a full run didn't go on over the names it printed: $(printf '%s' "${full_out}" | tail -2 | tr '\n' ' ')"
reset scripts/smoke-setup-incomplete-mutants.py
echo "C16 ok: setup-incomplete's mutants script is a helper of its own, and a crash in it, from apply or list, fails as a crash"

echo "Mutation anchors check smoke passed: 17 cases."
