#!/usr/bin/env bash
# Mutation check for skills off by default and the "Available to turn on" block (#462): each rule is broken in a copy
# of the tree, the copy is built, and scripts/smoke-skill-availability.sh must fail on the check named for that mutant
# (a failure on some other check does not count as a kill). Every mutant must build (a mutant that doesn't compile is a
# failure of this check, never a kill). The working tree is never changed: mutants are built in a temporary copy that
# links node_modules and vendor. Binds the smoke's port (base+143), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-availability-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Skill availability mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-skill-availability.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: only qa is on by default" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (start of its FAIL line) | file | text to find (exactly once; \n is a line break and
# {PIPE} is a "|", in both the text and its replacement) | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the off list is ignored|A1 only qa is on|packages/mindstone-core/src/skills/prompt.ts|  const offHere = (id: string) => !list && isOffByDefault(id);|  const offHere = (_id: string) => false;
a persona's list doesn't bring its off skills on|A2 a persona's list brings its off skills on|packages/mindstone-core/src/skills/prompt.ts|  const offHere = (id: string) => !list && isOffByDefault(id);|  const offHere = (id: string) => isOffByDefault(id);
a persona's list beats an Admin's Disable|A2 an Admin's Disable wins over the list|packages/mindstone-core/src/skills/prompt.ts|    skills: installed.filter((skill) => !isDisabled(skill.id) && !offHere(skill.id)),|    skills: installed.filter((skill) => (list?.includes(skill.id) ?? false) {PIPE}{PIPE} (!isDisabled(skill.id) && !offHere(skill.id))),
the built-ins are seeded on|A1 only qa is on|packages/mindstone-core/src/skills/defaults.ts|        writeInstalledMindStoneSkill(skillsDir, builtin.artifact, builtin.skillMarkdown ?? "", { offByDefault: true });|        writeInstalledMindStoneSkill(skillsDir, builtin.artifact, builtin.skillMarkdown ?? "");
a persona seeded first brings its skills in on|A1 a persona seeded first installs its skills off|packages/mindstone-core/src/persona/defaults.ts|      writeInstalledMindStoneSkill(options.skillsDir, entry.builtin!.artifact, entry.builtin!.skillMarkdown ?? "", { offByDefault: true });|      writeInstalledMindStoneSkill(options.skillsDir, entry.builtin!.artifact, entry.builtin!.skillMarkdown ?? "");
an upgrade seeds over a skill already installed|A1 an Admin's own skill under a built-in's id is never written over|packages/mindstone-core/src/skills/defaults.ts|      if (existsSync(join(skillsDir, id)) {PIPE}{PIPE} options.uninstalledBefore?.(id)) {|      if (options.uninstalledBefore?.(id)) {
the marker counts qa|A1 the next start records what was on|packages/mindstone-core/src/skills/defaults.ts|    .filter((id) => builtinIds.has(id) && !DEFAULT_SKILL_IDS.includes(id) && !disabled.ids.has(id) && !disabled.offByDefault.has(id))|    .filter((id) => builtinIds.has(id) && !disabled.ids.has(id) && !disabled.offByDefault.has(id))
Enable leaves the off entry|A6 Enable takes an off skill off the list|packages/mindstone-core/src/skills/disabled.ts|    current.ids.delete(skillId);\n    current.offByDefault.delete(skillId);|    current.ids.delete(skillId);
drafts reach the block|A3 a draft is never in it|packages/mindstone-core/src/skills/prompt.ts|  for (const id of [...turn.offByDefault].sort()) add(id, "off");|  for (const id of [...turn.offByDefault].sort()) add(id, "off");\n  for (const draft of discoverMindStoneSkills(skillsDir).filter((s) => s.source === "draft")) { const d = loadMindStoneSkillArtifact(`${skillsDir}/drafts`, draft.id, "draft"); if (d.ok) out.push({ id: draft.id, group: "off", artifact: d.skill.artifact }); }
a skill can close the block|A3 nothing can close the block|packages/mindstone-core/src/skills/prompt.ts|  return text.replace(/<\/(skill{PIPE}mindstone-skills{PIPE}available-to-turn-on)\b/gi, "</ $1");|  return text.replace(/<\/(skill{PIPE}mindstone-skills)\b/gi, "</ $1");
the block has no budget|A3 the full lines stop at the budget|packages/mindstone-core/src/skills/prompt.ts|    if (fullUsed + full.length <= budget && used + full.length + 1 <= room) {|    if (used + full.length + 1 <= room) {
listAvailable false is ignored|A3 listAvailable false: no block, the ids-only line back|packages/mindstone-core/src/skills/prompt.ts|  const listAvailable = options.listAvailable !== false;|  const listAvailable = true;
a User agent's turn gets the block|A2 a User agent's turn: no skills, no block|packages/mindstone-core/src/skills/prompt.ts|  if (availableBlock && !(turn.only && turn.only.length === 0)) lines.push(availableBlock.text);|  if (availableBlock) lines.push(availableBlock.text);
skill_describe returns the instructions|A4 never its instructions|packages/mindstone-core/src/skills/describe-tool.ts|    if (loaded.ok) artifact = loaded.skill.artifact;|    if (loaded.ok) artifact = { ...loaded.skill.artifact, description: loaded.skill.skillMarkdown ?? "" };
skill_describe reads a draft|A4 nothing for a draft|packages/mindstone-core/src/skills/describe-tool.ts|  if (!artifact) return notFound;|  if (!artifact) { const d = loadMindStoneSkillArtifact(`${skillsDir}/drafts`, wanted, "draft"); if (!d.ok) return notFound; artifact = d.skill.artifact; }
skill_load's off refusal says nothing of turning it on|A5 skill_load refuses an off skill, saying how it is turned on|packages/mindstone-core/src/skills/load-tool.ts|    if (turn.offByDefault.includes(wanted)) {|    if (turn.offByDefault.includes(wanted) && false) {
usage is written on every load|A7 not again within the hour|packages/mindstone-core/src/skills/usage.ts|export const SKILL_USAGE_WRITE_INTERVAL_MS = 60 * 60 * 1000;|export const SKILL_USAGE_WRITE_INTERVAL_MS = 0;
a link for the usage folder is followed|A7 a link for the folder is refused|packages/mindstone-core/src/skills/usage.ts|    if (stat.isSymbolicLink() {PIPE}{PIPE} !stat.isDirectory()) throw new Error(`${SKILL_USAGE_DIRNAME} in the skills directory is not a folder`);|    if (!stat.isDirectory() && !stat.isSymbolicLink()) throw new Error(`${SKILL_USAGE_DIRNAME} in the skills directory is not a folder`);
the gateway doesn't record loads|G4 and the load is recorded|packages/mindstone-gateway/src/index.ts|, onLoaded: (id) => noteSkillUsageWrite(recordMindStoneSkillLoad(skillsDir, id)) }),| }),
an older Console sees an off skill as on|G1 the 15 are off by default, and read as disabled for an older Console|packages/mindstone-gateway/src/index.ts|disabledList.ids.has(skill.id) {PIPE}{PIPE} (offByDefault(skill.id) && !onWithPersona(skill.id))) ? { disabled: true } : {}),|disabledList.ids.has(skill.id)) ? { disabled: true } : {}),
skill_describe offered with listAvailable false|G9 and no skill_describe|packages/mindstone-gateway/src/skill-tool.ts|  if (!skillsCatalogForTurn(turn) {PIPE}{PIPE} !skillsListAvailable(turn.config)) return false;|  if (!skillsCatalogForTurn(turn)) return false;
a non-owner is told the settings|A9 a non-owner's statement doesn't|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|    ...(options.owner !== false ? offToolsLines(options.off) : []),\n    ...whenToUse(names),|    ...offToolsLines(options.off),\n    ...whenToUse(names),
the owner isn't told what is off|G2 the statement names what is off|packages/mindstone-gateway/src/index.ts|  if (audience === "owner") options.offTools = offToolsForOwner(config);|  if (audience === "owner") options.offTools = [];
a built-in's catalog line is cut|A8 qa has 1 to 5 when-to-use lines within the limit|packages/mindstone-core/src/skills/qa.ts|    "Before a deploy, migration or destructive data change, or a change to authentication, credentials or other trust boundaries",|    "Before a deploy, migration or destructive data change",\n    "A change to authentication, credentials or other trust boundaries",
a terminal turn records nothing|T a terminal chat turn with skills in full didn't record it|packages/mindstone-core/src/chat/run.ts|, onFullForm: () => recordTerminalSkillsFullForm(skillsDirFromConfig(input.config)) },| },
the Pi adapter records nothing|T a Pi adapter turn with skills in full didn't record it|packages/mindstone-pi-adapter/src/index.ts|  if (skills.inPrompt.length + skills.listedOnly.length > 0) recordMindStoneSkillsFullForm(skillsDir);|  void recordMindStoneSkillsFullForm;
an upgrade ignores an Admin's removal (the reviewer's R4)|A1 an upgrade adds only integration-builder and godot, off|packages/mindstone-core/src/skills/defaults.ts|      if (existsSync(join(skillsDir, id)) {PIPE}{PIPE} options.uninstalledBefore?.(id)) {|      if (existsSync(join(skillsDir, id))) {
the pre-462 removals are ignored|A1 an upgrade adds only integration-builder and godot, off|packages/mindstone-core/src/skills/defaults.ts|  return (id) => PRE_462_DEFAULT_SKILL_IDS.includes(id) && (listed.has(id) {PIPE}{PIPE} audit?.installed.has(id) === true {PIPE}{PIPE} byPersona.has(id));|  return (_id) => false && listed.size + byPersona.size > 0;
a folder never seeded counts its missing built-ins as removed|A1 a folder never seeded has nothing removed|packages/mindstone-core/src/skills/defaults.ts|  if (!ownSeeded) return () => false;|  void ownSeeded;
every missing default built-in counts as removed (round 2 S2-1)|A1 with no install line in a log of seeding lines, a missing built-in isn't removed|packages/mindstone-core/src/skills/defaults.ts|PRE_462_DEFAULT_SKILL_IDS.includes(id) && (listed.has(id) {PIPE}{PIPE} audit?.installed.has(id) === true {PIPE}{PIPE} byPersona.has(id));|PRE_462_DEFAULT_SKILL_IDS.includes(id) && (listed.size + byPersona.size + (audit?.installed.size ?? 0) >= 0);
the seeded list is not evidence|A1 qa listed as seeded counts as removed without an audit line|packages/mindstone-core/src/skills/defaults.ts|(listed.has(id) {PIPE}{PIPE} audit?.installed|(listed.size < 0 {PIPE}{PIPE} audit?.installed
an unreadable audit log ignores the seeded personas|A1 an unreadable audit log falls back to the seeded personas' lists|packages/mindstone-core/src/skills/defaults.ts|  const byPersona = audit === undefined {PIPE}{PIPE} !audit.seeding ? seededPersonaSkills(options.personasDir) : new Set<string>();|  const byPersona = audit !== undefined && !audit.seeding ? seededPersonaSkills(options.personasDir) : new Set<string>();
the gateway reads no audit log for the skills|U a built-in an Admin removed with no audit line stays removed|packages/mindstone-gateway/src/index.ts|builtinRemovedBefore462(skillsDir, { personasDir: personasDirFromConfig(loaded.config, paths), dataDir: paths.dataDir });|builtinRemovedBefore462(skillsDir, { personasDir: personasDirFromConfig(loaded.config, paths) });
the count-only tail isn't reserved in the cap|A3 the count-only tail stays within the cap|packages/mindstone-core/src/skills/prompt.ts|shortNotice, close, availableMoreSentence(available.length, false)].reduce(|shortNotice, close].reduce(
the usage probe leaves its file|A7 the probe leaves no file behind|packages/mindstone-core/src/skills/usage.ts|    rmSync(probe, { force: true });|    void rmSync;
a missing audit log counts as a log with nothing installed (round 3 RA7)|A1 a deleted audit log falls back to the seeded personas' lists|packages/mindstone-core/src/skills/defaults.ts|  } catch {\n    return undefined;\n  }\n  const ids|  } catch {\n    return { installed: new Set<string>(), seeding: true };\n  }\n  const ids
a log with no seeding line is believed|A1 an emptied audit log falls back to the seeded personas' lists|packages/mindstone-core/src/skills/defaults.ts|  return { installed: ids, seeding: seedingLines > 0 };|  return { installed: ids, seeding: seedingLines >= 0 };
an install line in a log with no seeding line is ignored (round 4 RA18)|A1 an install line in a log with no seeding line still counts|packages/mindstone-core/src/skills/defaults.ts|(listed.has(id) {PIPE}{PIPE} audit?.installed.has(id) === true {PIPE}{PIPE} byPersona.has(id))|(listed.has(id) {PIPE}{PIPE} (audit?.seeding === true && audit.installed.has(id)) {PIPE}{PIPE} byPersona.has(id))
any audit action naming the skill counts as an install (round 3 RA12)|A1 a draft or uninstall line isn't install evidence|packages/mindstone-core/src/skills/defaults.ts|      if (event.action !== "skill_installed" {PIPE}{PIPE} typeof event.skill !== "string") continue;|      if (typeof event.skill !== "string") continue;
the count line reserved in its shorter form (round 3 RA13)|A3 no random block passes the cap|packages/mindstone-core/src/skills/prompt.ts|shortNotice, close, availableMoreSentence(available.length, false)].reduce(|shortNotice, close, availableMoreSentence(available.length, true)].reduce(
the count line reserved for one skill (round 3 RA14)|A3 no random block passes the cap|packages/mindstone-core/src/skills/prompt.ts|shortNotice, close, availableMoreSentence(available.length, false)].reduce(|shortNotice, close, availableMoreSentence(1, false)].reduce(
the marker counts off skills as on (the reviewer's R5)|A1 a marker written after seeding counts no off skill as on|packages/mindstone-core/src/skills/defaults.ts|.filter((id) => builtinIds.has(id) && !DEFAULT_SKILL_IDS.includes(id) && !disabled.ids.has(id) && !disabled.offByDefault.has(id))|.filter((id) => builtinIds.has(id) && !DEFAULT_SKILL_IDS.includes(id) && !disabled.ids.has(id))
the marker is written from a list it can't read|A1 no marker from a list that can't be read|packages/mindstone-core/src/skills/defaults.ts|    if (options.strict) throw new Error(`the list of disabled skills can't be read: ${disabled.error.split(":")[0]}`);|    void options;
the block has no hard cap|A3 the whole block stays within its cap with 400 skills|packages/mindstone-core/src/skills/prompt.ts|  const room = Math.max(0, maxChars - fixed);|  const room = Number.MAX_SAFE_INTEGER;
the usage probe always passes|A7 a folder that can't be written probes false|packages/mindstone-core/src/skills/usage.ts|export function probeMindStoneSkillUsageWritable(skillsDir: string, now: number = Date.now()): boolean {|export function probeMindStoneSkillUsageWritable(skillsDir: string, now: number = Date.now()): boolean {\n  if (now > 0) return true;
a failed record write is forgotten|A7 and remembered on disk|packages/mindstone-core/src/skills/usage.ts|    noteWriteFailed(skillsDir, now);\n    return false;\n  }\n}\n\n/** Remembers on disk|    return false;\n  }\n}\n\n/** Remembers on disk
the CLI's uninstall isn't audited|T a CLI uninstall wasn't audited|packages/mindstone-cli/src/index.ts|    if (!appendSkillAuditEvent(skillPaths.dataDir, { userId: "cli", via: "cli", action: "skill_uninstalled", skill: result.skillId })) {|    if (false) {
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
if anchors_only; then anchors_finish skill-availability "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Skill availability mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Skill availability mutation check passed: all ${killed} mutants killed by name."
