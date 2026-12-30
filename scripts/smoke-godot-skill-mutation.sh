#!/usr/bin/env bash
# Mutation check for the godot skill (#443, #449): each rule of the skill's text is removed from a copy of it, and two
# rules of the built-in are broken in a copy of core's dist, and scripts/smoke-godot-skill.sh must fail on the check named
# for that mutant (a failure on another check does not count as a kill). Needs the build (npm run build:mindstone). The
# working tree is never changed; the dist copy lives in a temporary folder next to dist and is removed on exit. Counts its
# mutants and refuses a run with fewer than there are.
#
# MUTATION_ANCHORS_ONLY=1 (scripts/lib/mutation-anchors.sh, #610): runs no smoke and copies no dist; each text mutant's
# text must still be in the skill's text (read from the build) exactly once, and each dist mutant's in its built file.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-godot-skill-mutation.XXXXXX")"
DIST_COPY="${PROJECT_ROOT}/packages/mindstone-core/dist-godot-mutant"
trap 'rm -rf "${WORK}" "${DIST_COPY}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Godot skill mutation check (bash ${BASH_VERSION}) =="
if anchors_only; then anchors_need_built godot-skill packages/mindstone-core/dist/index.js packages/mindstone-core/dist/skills/godot.js; fi
[[ -f packages/mindstone-core/dist/skills/godot.js ]] || { echo "FAIL: run npm run build:mindstone first" >&2; exit 1; }

run_smoke() { SMOKE_SKIP_BUILD=1 GODOT_SKILL_TEXT_FILE="${1:-}" GODOT_CORE_DIST="${2:-}" "${BASH}" scripts/smoke-godot-skill.sh </dev/null >"${WORK}/smoke.log" 2>&1; }
node --input-type=module -e 'import * as c from "./packages/mindstone-core/dist/index.js"; process.stdout.write(c.formatGodotSkillMarkdown());' >"${WORK}/text.md"
[[ -s "${WORK}/text.md" ]] || { echo "FAIL: could not read the skill text" >&2; exit 1; }
if ! anchors_only; then
  if ! run_smoke "${WORK}/text.md"; then echo "the unmutated text fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
  echo "unmutated: smoke passes"
fi

tried=0; killed=0
expect_kill() { # <name> <check id> (the smoke log is in ${WORK}/smoke.log)
  if grep -q '^PASS: godot skill smoke test' "${WORK}/smoke.log"; then echo "FAIL: mutant survived (the smoke passed): $1" >&2; exit 1; fi
  if grep -q "^FAIL: $2 " "${WORK}/smoke.log"; then killed=$((killed + 1)); echo "  killed: $1 ($2)"
  else echo "FAIL: mutant '$1' failed the smoke but not on $2:" >&2; grep '^FAIL' "${WORK}/smoke.log" >&2; exit 1; fi
}

# name | check that must fail | text to remove (exactly once)
TEXT_MUTANTS=""
IFS= read -r -d '' TEXT_MUTANTS <<'EOT' || true
no rule that the exit code is not the verdict|S4|**The exit code is not the verdict.**
no Godot-exits-0 statement|S4|Godot exits 0 on a parse error, and GUT exits 0 when it ran no tests
no summary-line rule|S4|- `Tests` equals `Passing Tests`, and is at least the number you expect.
no All tests passed rule|S4|- "All tests passed" appears, and the name of each test you wrote or ran is in the output.
no error-line grep|S4|run `grep -nE '^(SCRIPT ERROR|ERROR:)|Parse Error' /tmp/gut.log`; it must print nothing.
no trap for the parse error that still passes|S4|A parse error in a test script still ends with "All tests passed" and exit 0, because that script was skipped.
no --quit scope note|S4|`--quit` only loads what the main scene loads.
no report-the-command rule|S4|Report the exact command and the summary lines; don't report just "tests pass".
no import condition|S5|and after you add or rename a script that has a `class_name`
no class_names message|S5|Some GUT class_names have not been imported
no editor-open rule|S5|If the owner says the Godot editor is open on this folder, do not import
no godot --version first step|S6|Run `godot --version`.
no --with-godot message|S6|an Admin adds it by running the installer again with --with-godot (install-stack.ps1: -WithGodot)
no ban on installing|S6|Do not try to download or install it.
no not-available list|S6|Say so; do not improvise.
no licence rule|S7|record where it came from and its licence next to it
no unlicensed rule|S7|Don't pull an asset that is not licensed for this use
no deprecation note|S8|(wait_frames is deprecated)
no must-fail rule|S8|A test that cannot fail is not a test
no tidy-tree rule|S8|nothing under `.godot/`
a command that is not headless|S3|godot --headless --path . --quit
the import command is changed|S3|godot --headless --path . --import
the GUT command loses -gexit|S3|-gexit -gdisable_colors
EOT
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  tried=$((tried + 1))
  name="${line%%|*}"; rest="${line#*|}"; id="${rest%%|*}"; remove="${rest#*|}"
  REMOVE="${remove}" IN="${WORK}/text.md" OUT="${WORK}/m.md" python3 -I - <<'PY' || { if anchors_only; then anchors_stale "${name}" "its text is not in the skill exactly once"; continue; fi; echo "FAIL: mutant ${tried} (${name}): its text is not in the skill exactly once" >&2; exit 1; }
import os, sys
s = open(os.environ["IN"]).read()
r = os.environ["REMOVE"]
if s.count(r) != 1:
    sys.exit(1)
open(os.environ["OUT"], "w").write(s.replace(r, ""))
PY
  if anchors_only; then anchors_ok; continue; fi
  if run_smoke "${WORK}/m.md"; then :; fi
  expect_kill "${name}" "${id}"
done <<<"${TEXT_MUTANTS}"

# Mutants of the built-in itself: a copy of core's dist, one line changed.
mutate_dist() { # <name> <id> <file under dist> <find> <replace>
  tried=$((tried + 1))
  if anchors_only; then anchors_edit "packages/mindstone-core/dist/$3" "$4" "$5"; anchors_mutant "$1"; return 0; fi
  rm -rf "${DIST_COPY}"; cp -R packages/mindstone-core/dist "${DIST_COPY}"
  FILE="${DIST_COPY}/$3" FIND="$4" REPL="$5" python3 -I - <<'PY' || { echo "FAIL: dist mutant (${1}): its text is not in the file exactly once" >&2; exit 1; }
import os, sys
f = os.environ["FILE"]; s = open(f).read()
if s.count(os.environ["FIND"]) != 1:
    sys.exit(1)
open(f, "w").write(s.replace(os.environ["FIND"], os.environ["REPL"]))
PY
  run_smoke "${WORK}/text.md" "${DIST_COPY}/index.js" || true
  expect_kill "$1" "$2"
}
mutate_dist "the built-in ships a file" S1 skills/artifacts.js "skillMarkdown: formatGodotSkillMarkdown()," 'skillMarkdown: formatGodotSkillMarkdown(), files: [{ path: "helper.sh", sha256: "0", size: 1 }],'
mutate_dist "godot is one of the skills earlier releases turned on" S2 skills/defaults.js 'export const PRE_462_DEFAULT_SKILL_IDS = Object.freeze([' 'export const PRE_462_DEFAULT_SKILL_IDS = Object.freeze(["godot",'
mutate_dist "godot has no needs entry" S1 skills/describe-tool.js 'Godot in the sandbox image (install-stack.sh --with-godot, install-stack.ps1 -WithGodot) and the shell tools turned on' 'nothing'
mutate_dist "the text has a non-ASCII character" S1 skills/godot.js 'Work on a Godot 4' 'Work on a Godot 4 café'
if anchors_only; then anchors_finish godot-skill "exactly once"; fi

EXPECTED=27
[[ "${tried}" == "${EXPECTED}" && "${killed}" == "${EXPECTED}" ]] || { echo "FAIL: ${tried} mutants tried and ${killed} killed, expected ${EXPECTED}" >&2; exit 1; }
echo "PASS: all ${killed} mutants of the godot skill fail their named check"
