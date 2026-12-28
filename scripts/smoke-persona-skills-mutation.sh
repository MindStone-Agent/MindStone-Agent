#!/usr/bin/env bash
# Mutation check for the analyst personas (base entries and overlays) and their built-in skills (smoke-skill-load.sh U9): each rule is broken
# in a copy of the tree, the copy is built, and scripts/smoke-skill-load.sh must fail on the check named for that
# mutant (a failure on some other check does not count as a kill). Every mutant must build (a mutant that doesn't
# compile is a failure of this check, never a kill). The working tree is never changed: mutants are built in a
# temporary copy that links node_modules and vendor. Binds the smoke's port (base+91), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-persona-skills-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Analyst personas and skills mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-skill-load.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: skills reach a pi-session turn" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (start of its FAIL line) | file | text to find (exactly once; \n is a line break;
# {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
a persona skill seeded by default|U9 the defaults are only qa|packages/mindstone-core/src/skills/defaults.ts|export const DEFAULT_SKILL_IDS: readonly string[] = ["qa"];|export const DEFAULT_SKILL_IDS: readonly string[] = ["qa", "control-mapping"];
the security skills dropped from the built-ins|U9 assessment-plan is a built-in with its text|packages/mindstone-core/src/skills/artifacts.ts|    ...SECURITY_ASSESSMENT_SKILLS.map(|    ...SECURITY_ASSESSMENT_SKILLS.slice(0, 0).map(
a skill's text lost|U9 control-mapping is a built-in with its text|packages/mindstone-core/src/skills/grc-compliance.ts|"control-mapping": CONTROL_MAPPING_MARKDOWN,|"control-mapping": "# Control mapping",
the GRC persona suggests labels, not its skills|U9 persona grc_compliance_analyst suggests its skills by id|packages/mindstone-core/src/profile/definitions.ts|    suggestedSkills: ["control-mapping", "policy-gap-review"],|    suggestedSkills: ["control mapping", "policy review"],
the security persona removed|U9 persona security_assessment_analyst exists|packages/mindstone-core/src/profile/definitions.ts|    id: "security_assessment_analyst",|    id: "software_engineering_partner",
GRC: not legal advice dropped|U9 GRC boundary: not legal advice|packages/mindstone-core/src/profile/definitions.ts|    boundaries: ["not legal advice", |    boundaries: [
security: authorized testing dropped|U9 security boundary: authorized testing only|packages/mindstone-core/src/profile/definitions.ts|    boundaries: ["only plan or support testing the owner is authorized to perform", |    boundaries: [
findings-writeup scores without inputs|U9 findings-writeup: no score without inputs|packages/mindstone-core/src/skills/security-assessment.ts|Otherwise write "CVSS: not scored (missing: <metrics>)" and keep|Otherwise estimate a score and keep
control-mapping maps without a citation|U9 control-mapping: kb_search and a citation for every mapping|packages/mindstone-core/src/skills/grc-compliance.ts|A mapping without a cited passage is a gap, not coverage.|Cite where convenient.
exec-summary claims a deck with no tool|U9 exec-summary: says when the decks tool is missing|packages/mindstone-core/src/skills/security-assessment.ts|say that the decks tool is not installed on this install and give|give
the GRC overlay drops a skill|U9 overlay grc-compliance-analyst lists its skills|packages/mindstone-core/assets/personas/grc-compliance-analyst/skills.json|["control-mapping", "policy-gap-review", "qa"]|["control-mapping", "qa"]
the security overlay lists a skill that isn't a built-in|U9 overlay security-assessment-analyst lists only built-ins|packages/mindstone-core/assets/personas/security-assessment-analyst/skills.json|"exec-summary", "qa"]|"exec-summary", "qa", "pentest-exploits"]
the GRC overlay's safety.md loses not legal advice|U9 overlay grc-compliance-analyst has its boundaries|packages/mindstone-core/assets/personas/grc-compliance-analyst/safety.md|- Not legal advice.|- Be careful.
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qF "FAIL ${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish persona-skills "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Analyst personas and skills mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Analyst personas and skills mutation check passed: all ${killed} mutants killed by name."
