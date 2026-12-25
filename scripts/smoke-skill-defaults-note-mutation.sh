#!/usr/bin/env bash
# Mutation check for the upgraded install's skills note and trim (#462, part B): each rule is broken in a copy of the
# tree, the copy is built, and scripts/smoke-skill-defaults-note.sh must fail on the check named for that mutant
# (a failure on some other check does not count as a kill). Every mutant must build (a mutant that doesn't compile is a
# failure of this check, never a kill). The working tree is never changed: mutants are built in a temporary copy that
# links node_modules and vendor. Binds the smoke's port (base+144), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-defaults-note-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Skills note and trim mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-skill-defaults-note.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: the upgraded install's note" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (start of its FAIL line) | file | text to find (exactly once; \n is a line break and
# {PIPE} is a "|", in both the text and its replacement) | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
unknown counts as unused|N2 under 30 days, nothing is unused|packages/mindstone-core/src/skills/defaults-note.ts|  const known = unknownReason === undefined;|  const known = true;
the 30 days are not waited for|N2 under 30 days, nothing is unused|packages/mindstone-core/src/skills/defaults-note.ts|  else if (since > windowStart {PIPE}{PIPE} since > now) unknownReason = "too_soon";\n|
a recent load is ignored|N1 loaded in 30 days is used|packages/mindstone-core/src/skills/defaults-note.ts|    else if (lastLoad && Date.parse(lastLoad) > windowStart) reason = "loaded";\n|
a persona's listing is ignored|N1 listed by the active persona is used|packages/mindstone-core/src/skills/defaults-note.ts|    else if (listedLive) reason = "listed";\n|
an inactive persona's listing counts as a use|N7 but isn't a use|packages/mindstone-core/src/skills/defaults-note.ts|    const listedLive = listedBy.some((lister) => lister.kind === "workflow" {PIPE}{PIPE} referenced.has(lister.id.toLowerCase()));|    const listedLive = listedBy.length > 0;
a skill turned on lately counts as unused|N1 turned on in 30 days is used|packages/mindstone-core/src/skills/defaults-note.ts|    else if (turnedOn && Date.parse(turnedOn) > windowStart) reason = "recently_on";\n|
a full-form turn is ignored|N3 a full-form turn in 30 days is unknown, never unused|packages/mindstone-core/src/skills/defaults-note.ts|  else if (usage.fullFormAt && Date.parse(usage.fullFormAt) > windowStart) unknownReason = "full_form";\n|
a failed usage write is ignored|N3 a usage write that failed is unknown, never unused|packages/mindstone-core/src/skills/defaults-note.ts|  else if (!writable {PIPE}{PIPE} input.writeFailedAt !== undefined {PIPE}{PIPE}|  else if (!writable {PIPE}{PIPE}
the etag isn't checked|N5 a stale etag is refused|packages/mindstone-core/src/skills/defaults-note.ts|  if (request.etag !== note.etag) return|  if (false) return
qa can be trimmed|N5 qa is refused|packages/mindstone-core/src/skills/defaults-note.ts|  if ((ids as string[]).includes("qa")) return|  if (false) return
a closed note still shows|N6 kept closes the note|packages/mindstone-core/src/skills/defaults-note.ts|    show: builtinsOnBefore.length > 0 && state === "open" && skills.length > 0,|    show: builtinsOnBefore.length > 0 && skills.length > 0,
trim disables instead|G5 off by default, not disabled, not uninstalled|packages/mindstone-gateway/src/index.ts|        listed = setMindStoneSkillsOffByDefault(skillsDir, checked.skills.map((skill) => skill.id));|        listed = (checked.skills.forEach((skill) => setMindStoneSkillDisabled(skillsDir, skill.id, true)), { ok: true, changed: [] } as ReturnType<typeof setMindStoneSkillsOffByDefault>);
the audit loses the reason|G5 each is audited with who and why|packages/mindstone-gateway/src/index.ts|action: "skill_turned_off", skill: skill.id, reason: skill.unused ? "unused_30_days" : "admin_chose", offByDefault: true });|action: "skill_turned_off", skill: skill.id, reason: "admin_chose", offByDefault: true });
trim leaves the note open|G5 the note is closed|packages/mindstone-gateway/src/index.ts|        if (readSkillDefaultsPolicy(skillsDir)) closeSkillDefaultsNote(skillsDir, "trimmed");|        void 0;
keep leaves the note open|G8 keep closes the note|packages/mindstone-gateway/src/index.ts|          closeSkillDefaultsNote(skillsDir, "kept");|          void 0;
a refusal comes without the note (every 409 shares it)|G4 an unknown id is refused, with the note|packages/mindstone-gateway/src/index.ts|refuse(409, { error, code, note: now }, { reason: code, target: "skill_defaults" });|refuse(409, { error, code, ...(now === undefined ? { note: now } : {}) }, { reason: code, target: "skill_defaults" });
a trim's 409 skips the shared refusal|G4 an unknown id is refused, with the note|packages/mindstone-gateway/src/index.ts|        if (checked.status === 409) conflict(checked.code, checked.error);|        if (checked.status === 409) refuse(409, { error: checked.error, code: checked.code }, { reason: checked.code, target: "skill_defaults" });
Keep rewrites a note closed elsewhere|G5 a Keep after the note closed is refused, with the note|packages/mindstone-gateway/src/index.ts|        if (note.state !== "open") {\n          // Closed elsewhere|        if (note.state !== "open" && false) {\n          // Closed elsewhere
no_note carries no note (round 3 RB8)|G8 no marker: nothing to close, with the note|packages/mindstone-gateway/src/index.ts|          conflict("no_note", "there is no note to close on this install");|          refuse(409, { error: "there is no note to close on this install", code: "no_note" }, { reason: "no_note", target: "skill_defaults" });
GET /admin/skills loses listedBy|G2 GET /admin/skills carries listedBy|packages/mindstone-gateway/src/index.ts|      ...(skill.source === "installed" && listers.bySkill[skill.id]?.length ? { listedBy:|      ...(false && listers.bySkill[skill.id]?.length ? { listedBy:
a terminal turn records nothing, so the note suggests|T after a terminal turn, usage is unknown and nothing is suggested|packages/mindstone-core/src/chat/run.ts|, onFullForm: () => recordTerminalSkillsFullForm(skillsDirFromConfig(input.config)) },| },
the usage folder isn't probed|N3 a usage folder that can't be written is unknown, after a restart too|packages/mindstone-core/src/skills/defaults-note.ts|  const writable = input.probe === false {PIPE}{PIPE} probeMindStoneSkillUsageWritable(input.skillsDir, now);|  const writable = input.probe === false {PIPE}{PIPE} now > 0 {PIPE}{PIPE} probeMindStoneSkillUsageWritable(input.skillsDir, now);
a failure kept on disk is ignored|N3 a write that failed in the last 30 days, kept on disk, is unknown|packages/mindstone-core/src/skills/defaults-note.ts| {PIPE}{PIPE} (usage.writeFailedAt !== undefined && Date.parse(usage.writeFailedAt) > windowStart)) unknownReason = "write_failed";|) unknownReason = "write_failed";
the etag leaves out the note's state|N5 the etag changes when the note is closed|packages/mindstone-core/src/skills/defaults-note.ts|update(JSON.stringify(body))|update(JSON.stringify({ ...body, state: "open" }))
a closed note still takes a trim|N5 a closed note refuses a trim|packages/mindstone-core/src/skills/defaults-note.ts|  if (note.state !== "open") return|  if (false) return
an Admin's own skill under a built-in's id counts as a built-in on (the reviewer's R7)|N5 an Admin's own skill under a built-in's id isn't listed|packages/mindstone-core/src/skills/defaults.ts|      return loaded.ok && loaded.skill.artifact.origin === "builtin";|      return loaded.ok;
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, find, replace = sys.argv[1], unescape(sys.argv[2]), unescape(sys.argv[3])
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
  elif grep -qF "FAIL ${expect}" "${WORK}/smoke.log" || grep -qF "FAIL: ${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish skill-defaults-note "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Skills note and trim mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Skills note and trim mutation check passed: all ${killed} mutants killed by name."
