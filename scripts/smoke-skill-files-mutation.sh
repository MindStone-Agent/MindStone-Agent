#!/usr/bin/env bash
# Mutation check for skills with files (#403): each guard is broken in a copy of the tree, the copy is built, and
# scripts/smoke-skill-files.sh must fail on the check named for that mutant (a failure on some other check does not
# count as a kill). Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill).
# The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds
# the smoke's port (base+100), one mutant at a time.
#
# Not here: O_NOFOLLOW is a mutant below (the swap-to-a-link check names it by its message); the Docker leg's
# mutant (the sandbox's `:ro` on /skills dropped from compose.yml) is killed by scripts/smoke-sandbox.sh's compose
# check, which needs Docker and runs by hand.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-files-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Skill files mutation check =="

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
SMOKE_PORT="$(( ${MINDSTONE_SMOKE_PORT_BASE:-19800} + 100 ))"
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-skill-files.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Skill files smoke test passed." "${WORK}/smoke.log"
}
# The run got to its end: the core checks printed their summary and every section ran.
run_completed() {
  grep -q "^skill files core checks: " "${WORK}/smoke.log" && grep -q "^Skill files smoke: every section ran.$" "${WORK}/smoke.log"
}
# A kill is the named check's own FAIL line (the name exactly), and not an exception reported under it.
failed_by_name() {
  python3 -c '
import sys
log, name = sys.argv[1], sys.argv[2]
for line in open(log, errors="replace"):
    line = line.rstrip("\n")
    if line == "FAIL " + name or (line.startswith("FAIL " + name + ": ") and not line.startswith("FAIL " + name + ": threw")):
        sys.exit(0)
sys.exit(1)
' "${WORK}/smoke.log" "$1"
}
# What a run may leave behind: its temporary folders, a gateway still listening on the smoke's port, and
# anything new at the top of the copied tree.
leftovers() {
  { ls -d "${TMPDIR:-/tmp}"/*skill-files-* 2>/dev/null || true; }
  if curl -s -m 2 -o /dev/null "http://127.0.0.1:${SMOKE_PORT}/health"; then echo "a gateway still listening on ${SMOKE_PORT}"; fi
  { ls -A "${WORK}/tree" | grep -vxF -f "${WORK}/tree-entries" || true; }
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep -E '^FAIL' "${WORK}/smoke.log" | head -20; tail -10 "${WORK}/smoke.log"; exit 1; fi
if ! anchors_only && grep -q '^FAIL' "${WORK}/smoke.log"; then echo "the unmutated copy printed a FAIL line:"; grep '^FAIL' "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes ($(grep -c '^PASS' "${WORK}/smoke.log") checks)"
anchors_only || cp "${WORK}/smoke.log" "${WORK}/clean.log"
anchors_only || ls -A "${WORK}/tree" >"${WORK}/tree-entries"
anchors_only || BEFORE_LEFTOVERS="$(leftovers)"

# Every check on a skill's files is in code.ts (#403); files-mirror.ts only says which skills the mirror gets.
F=packages/mindstone-core/src/skills/code.ts
M=packages/mindstone-core/src/skills/code.ts
W=packages/mindstone-core/src/skills/files-mirror.ts
A=packages/mindstone-core/src/skills/artifacts.ts
G=packages/mindstone-gateway/src/index.ts
# name | the check that must fail (start of its FAIL line) | file | text to find (exactly once; \n is a line break;
# {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<EOT || true
hard links allowed|F2 a hard-linked file is refused|${F}|  if (stat.isFile() && stat.nlink > 1) return "has another hard link";\n|
linux: entries named by path, not through the open folder|F2 without fd-relative names, a folder another user can change is refused|${F}|    return lstatSync("/proc/self/fd").isDirectory() ? "/proc/self/fd" : undefined;|    return undefined;
a folder another user can change is read|F2 without fd-relative names, a folder another user can change is refused|${F}|    if (!fdRoot && writableByAnother(stat)) return|    if (!fdRoot && Math.random() < 0 && writableByAnother(stat)) return
the folders above the files folder are not checked|F2 without fd-relative names, a folder above the files folder that another user can change is refused|${F}|      if (above) return refuse(|      if (Math.random() < 0 && above) return refuse(
the folders above are judged by the path as given, not the real one|F2 without fd-relative names, a folder above reached through a link is judged by its real path|${F}|  let current = realOrResolvedFromParent(path);|  let current = resolve(path);
a leftover is aged by its modification time alone|F2 a leftover is aged from its last change or rename, not its modification time alone|${A}|      if (now - Math.max(stat.mtimeMs, stat.ctimeMs) < INSTALL_LEFTOVER_AGE_MS) continue;|      if (now - stat.mtimeMs < INSTALL_LEFTOVER_AGE_MS) continue;
the files folder is not checked again at the end|F2 the files folder swapped for a link after it is opened is refused|${F}|    for (const folder of opened) {\n      let now: Stats;|    for (const folder of opened.slice(1)) {\n      let now: Stats;
the sandbox copy reads SKILL.md through a link|F3 an installed SKILL.md that is a link is not published|${F}|  const md = readRegularFileNoFollow(join(skillDir, "SKILL.md"), SANDBOX_SKILL_MD_MAX_BYTES, "SKILL.md");|  const md = { ok: true as const, bytes: readFileSync(join(skillDir, "SKILL.md")), error: "" };
the installed skill is not put back after a failed swap|F2 a failure after the installed skill was moved aside puts it back|${A}|    if (old && !pathPresent(installedDir)) renameSync(old, installedDir);|
leftovers not swept when skills are listed|F2 install leftovers older than a minute are swept when skills are listed|${A}|  if (source === "installed") sweepInstallLeftovers(dir);|
leftovers not swept before an install|F2 install leftovers older than a minute are swept before an install|${A}|  const fresh = !existsSync(join(installedDir, "skill.json"));\n  sweepInstallLeftovers(skillsDir);|  const fresh = !existsSync(join(installedDir, "skill.json"));
the version skips the text rule|F2 --from-dir refuses hidden, direction and control characters|${F}|  if (meta.version !== undefined && !/^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}\$/.test(meta.version)) return|  if (Math.random() < 0) return
an open can hang on a FIFO (no O_NONBLOCK)|F2 a FIFO swapped in after the walk doesn't hang the read|${F}|fd = openSync(path, fsConstants.O_RDONLY {PIPE} O_NOFOLLOW {PIPE} O_NONBLOCK);|fd = openSync(path, fsConstants.O_RDONLY {PIPE} O_NOFOLLOW);
folders not checked again after the read|F2 a folder swapped for a link during the walk is not followed|${F}|      if (now.dev !== folder.dev {PIPE}{PIPE} now.ino !== folder.ino) return refuse(|      if (Math.random() < 0) return refuse(
MAX_DIRS 256 to 2560|F2 more than 256 folders refused|${F}|  maxDirs: 256,|  maxDirs: 2560,
no running total while reading|F2 the total is checked while reading|${F}|      if (total > SKILL_FILES_LIMITS.maxTotalBytes) return refuse(|      if (Math.random() < 0) return refuse(
the pack check is case-sensitive|F2 a pack's FILES/ folder in any case is refused|${F}|files(\\/{PIPE}\$)/i.test(archivePath)|files(\\/{PIPE}\$)/.test(archivePath)
install writes the files in place, not staged|F2 a failure part-way through an install leaves the installed skill as it was|${A}|    writeSkillFilesTree(staging, checked.entries);|    writeSkillFilesTree(installedDir, checked.entries);
--from-dir skips the admin text checks|F2 --from-dir refuses hidden, direction and control characters|${F}|  if (parseSkillProposal(fields, limits)) return undefined;|  return undefined;
the mirror trusts its caller's ids|F3 the mirror refuses a skill id that isn't one|${M}|    const idError = validateSkillId(id);\n    if (idError) {|    const idError = Math.random() < 0 ? validateSkillId(id) : undefined;\n    if (idError) {
a mirror folder is made before it is placed|F3 a folder that would be inside the data directory isn't made|${M}|  if (before) return { ok: false, error: before };|
a second files path in the pack-install code|F6 nothing outside the listed paths touches a skill's files folder|packages/mindstone-core/src/packs/lifecycle.ts|    const withinKb = kbMatch[1];|    const withinKb = kbMatch[1];\n    const skillCopy = join(dataDir, "skills", "pack-skill", "files"); void skillCopy;
an aliased import of SKILL_FILES_DIRNAME|F6 nothing outside the listed paths touches a skill's files folder|${G}|import { startSkillFilesSync, type SkillFilesSync } from "./skill-files-sync.js";|import { startSkillFilesSync, type SkillFilesSync } from "./skill-files-sync.js";\nimport { SKILL_FILES_DIRNAME as SKILL_SUBDIR } from "@mindstone-agent/core";\nexport const skillSubdir = SKILL_SUBDIR;
links, FIFOs and devices allowed in the walk|F2 a FIFO is refused|${F}|  if (!stat.isFile() && !stat.isDirectory()) return stat.isSymbolicLink() ? "is a link" : "is not a regular file or a folder";\n|
no device and inode match after open|F2 a file swapped after the walk is refused|${F}|    if (expect && (stat.dev !== expect.dev {PIPE}{PIPE} stat.ino !== expect.ino)) return { ok: false, error:|    if (expect && Math.random() < 0 && (stat.dev !== expect.dev {PIPE}{PIPE} stat.ino !== expect.ino)) return { ok: false, error:
open follows a link (no O_NOFOLLOW)|F2 a SKILL.md that is a link is refused|${F}|fd = openSync(path, fsConstants.O_RDONLY {PIPE} O_NOFOLLOW {PIPE} O_NONBLOCK);|fd = openSync(path, fsConstants.O_RDONLY {PIPE} O_NONBLOCK);
the path-part pattern loosened|F2 ../ escape refused|${F}|const SKILL_FILE_PART = /^[A-Za-z0-9_](?:[A-Za-z0-9._+-]{0,98}[A-Za-z0-9_+-])?\$/;|const SKILL_FILE_PART = /^[^/]+\$/;
the reserved names allowed|F2 files/SKILL.md refused|${F}|  if (parts.length === 1 && RESERVED_TOP_LEVEL.has(path.toLowerCase())) return|  if (Math.random() < 0 && parts.length === 1 && RESERVED_TOP_LEVEL.has(path.toLowerCase())) return
case clashes allowed|F2 A.md and a.md refused|${F}|    if (other !== undefined) return { error:|    if (false && other !== undefined) return { error:
file-versus-folder clashes allowed|F2 a and a/b refused|${F}|      if (folder !== undefined) return {|      if (false && folder !== undefined) return {
MAX_FILES 200 to 2000|F2 201 files refused|${F}|  maxFiles: 200,|  maxFiles: 2000,
MAX_FILE_BYTES plus 1 MiB|F2 a 2 MiB + 1 file refused|${F}|  maxFileBytes: 2 * 1024 * 1024,|  maxFileBytes: 3 * 1024 * 1024,
MAX_TOTAL_BYTES doubled|F2 8 MiB + 1 total refused|${F}|  maxTotalBytes: 8 * 1024 * 1024,|  maxTotalBytes: 16 * 1024 * 1024,
MAX_DEPTH 8 to 16|F2 depth 9 refused|${F}|  maxDepth: 8,|  maxDepth: 16,
the limits tightened by one|F1 edge controls accepted: 200 files|${F}|  maxFiles: 200,|  maxFiles: 199,
the writer trusts its caller|F2 writer refuses an unchecked path|${F}|    if (pathError) throw new SkillFilesError(pathError, "invalid_files", typeof entry.path === "string" ? entry.path : undefined);\n|
no sha256 check against the manifest|F2 a draft changed after build is refused|${F}|    if (want.has(path) && want.get(path) !== sha256) return|    if (false && want.has(path) && want.get(path) !== sha256) return
no path-set check against the manifest|F2 a file added to the draft is refused|${F}|  if (extra.length > 0 {PIPE}{PIPE} missing.length > 0) {|  if (false) {
non-canonical base64 decoded|F4 non-canonical base64 refused|${F}|    if (bytes.toString("base64") !== content) return refuse(|    if (false && bytes.toString("base64") !== content) return refuse(
an upload's sha256 not checked|F4 mismatched sha256 refused|${F}|    if (record.sha256 !== undefined && (|    if (Math.random() < 0 && record.sha256 !== undefined && (
the loader skips the manifest check|F2 a malformed manifest fails the load|${A}|  const files = parseSkillFilesManifest(record.files);|  const files = { ok: true, manifest: (Array.isArray(record.files) ? record.files : []) } as { ok: true; manifest: SkillFileManifestEntry[] } {PIPE} { ok: false; error: string };
install skips the manifest|F2 a draft changed after build is refused|${A}|  const files = readSkillFilesDir(join(draftsDir, skillId, SKILL_FILES_DIRNAME), { expect: loaded.skill.artifact.files ?? [] });|  const files = readSkillFilesDir(join(draftsDir, skillId, SKILL_FILES_DIRNAME), {});
the writer drops a skill's files|F2 writer refuses to drop a skill's files|${A}|  if (options.files === undefined && installedSkillHasFiles(skillsDir, artifact.id)) {|  if (false && options.files === undefined && installedSkillHasFiles(skillsDir, artifact.id)) {
the proposal pre-check removed|F4 proposal over a skill with files gets 409|packages/mindstone-core/src/channels/approval-actions.ts|    if (installedSkillHasFiles(options.skillsDir, skill.id)) {|    if (Math.random() < 0 && installedSkillHasFiles(options.skillsDir, skill.id)) {
a pack carries skill files|F2 a pack with skill files is refused|${F}|  if (/^skills\\/[^/]+\\/files(\\/{PIPE}\$)/i.test(archivePath)) return|  if (Math.random() < 0) return
a pack's skill.json lists files|F2 a pack whose skill.json lists files is refused|${F}|    if (packedSkill && typeof packedSkill === "object" && "files" in packedSkill) return|    if (Math.random() < 0) return
a pack replaces a skill with files|F2 a pack over an installed skill with files is refused|packages/mindstone-core/src/packs/lifecycle.ts|    if (installedSkillHasFiles(join(dataDir, "skills"), skillId)) {|    if (false) {
the mirror publishes without verifying|F3 a tampered installed file is not published|${M}|  const files = readSkillFilesDir(join(skillDir, SKILL_FILES_DIRNAME), { expect: manifest });|  const files = readSkillFilesDir(join(skillDir, SKILL_FILES_DIRNAME), {});
the mirror keeps what it doesn't publish|F3 uninstall removes the mirror|${M}|    rmSync(join(root, name), { recursive: true, force: true });\n    removed.push(name);|    removed.push(name);
the mirror ignores the disabled list|F3 a disabled skill's files are withdrawn|${W}|  for (const id of [...active.skills.map((summary) => summary.id), ...active.offByDefault]) {|  for (const id of [...active.skills.map((summary) => summary.id), ...active.offByDefault, ...active.disabled]) {
the mirror follows links (stat, not lstat)|F3 a link named as a skill id is replaced, its target untouched|${M}|    return lstatSync(path).isDirectory();|    return lstatSync(realpathSync(path)).isDirectory();
the mirror manages an unmarked folder|F3 an unmarked folder is not managed|${M}|  if (!markerStat?.isFile()) return {|  if (false && !markerStat?.isFile()) return {
the mirror may sit in the data directory|F3 a folder inside the data directory is not managed|${M}|      if (within(root, protectedDir)) return|      if (false && within(root, protectedDir)) return
the mirror may hold the data directory|F3 a folder holding the data directory is not managed|${M}|      if (within(protectedDir, root)) return|      if (false && within(protectedDir, root)) return
a pass doesn't check the folder again|F3 a pass over a folder that has become the skills directory deletes nothing|${M}|  const rootCheck = checkSkillFilesMirrorRoot(input.mirrorDir, { dataDir: input.dataDir, skillsDir: input.skillsDir });|  const rootCheck = { ok: true, root: realpathSync(input.mirrorDir) } as SkillFilesMirrorRootCheck;
doctor passes a folder the gateway won't manage|F3 doctor fails on a folder the gateway won't manage|packages/mindstone-core/src/doctor/doctor.ts|        root.ok ? "pass" : "fail",|        "pass",
doctor quiet with no skill-files folder|F3 doctor warns with no skill-files folder|packages/mindstone-core/src/doctor/doctor.ts|    if (!mirror) {|    if (Math.random() < 0) {
doctor quiet with the sandbox off|F3 doctor warns with the sandbox off|packages/mindstone-core/src/doctor/doctor.ts|    } else if (config?.sandbox?.enabled !== true) {|    } else if (Math.random() < 0) {
the 12 MiB cap lifted|F4 12 MiB + 1 upload gets 413|${G}|    raw = await readBodyCapped(req, SKILL_FILES_LIMITS.maxRequestBytes);|    raw = await readBodyCapped(req, Infinity);
256 KB without files lifted|F4 a 300 KB body without files still gets 400|${G}|  if (record.files === undefined && raw.byteLength > 256 * 1024) {|  if (false) {
install doesn't sync the mirror|F4 install fills the mirror before the answer|${G}|      // Its files reach the sandbox's /skills before the answer does.\n      syncSkillFilesNow();|      // (mutant)
disable doesn't sync the mirror|F4 disable withdraws the files from the mirror|${G}|      // A disabled skill's files leave the sandbox's /skills; enabled, they come back (#403).\n      syncSkillFilesNow();|      // (mutant)
uninstall doesn't sync the mirror|F4 DELETE removes the skill and its mirror|${G}|      // Its files leave the sandbox's /skills too (#403).\n      syncSkillFilesNow();|      // (mutant)
the pointer after the body|F5 the pointer survives the cut|packages/mindstone-core/src/skills/prompt.ts|  const fields = [...(note ? [note] : []), ...head, body];|  const fields = [...head, body, ...(note ? [note] : [])];
any turn is pointed at /skills|F4 other turns are not pointed at /skills|${G}|  if (audience !== "owner" {PIPE}{PIPE} config?.sandbox?.enabled !== true|  if (config?.sandbox?.enabled !== true
a turn without read or bash is pointed at /skills|F4 a turn with neither read nor bash is not pointed at /skills|${G}|  if (!tools.includes("read") && !tools.includes("bash")) return {};|
the sandbox tools don't say where skills' files are|F4 the sandbox tools say where skills' files are|packages/mindstone-gateway/src/sandbox-tools.ts|  const note = sandboxNote(input.sandbox.egress, input.sandbox.skillFiles);|  const note = sandboxNote(input.sandbox.egress);
the mirror copies files itself (bypasses code.ts)|F6 sandbox mount source (reconcileSkillFilesMirror) calls code.ts|${W}|  return syncSkillFilesMirror({ ...input, wanted: skillsToPublish(input.skillsDir) });|  for (const [id, s] of skillsToPublish(input.skillsDir)) process.getBuiltinModule("node:fs").cpSync(\`\${s.dir}/files\`, \`\${input.mirrorDir}/\${id}\`, { recursive: true });\n  return { published: new Map(), written: [], removed: [], refused: [] };
a second path lists a skill's files itself|F6 nothing outside the listed paths touches a skill's files folder|packages/mindstone-core/src/skills/load-tool.ts|const SKILL_LOAD_PARAMETERS = {|export function listSkillFilesQuickly(dir: string): string[] {\n  return process.getBuiltinModule("node:fs").readdirSync(\`\${dir}/files/\`);\n}\nconst SKILL_LOAD_PARAMETERS = {
the install path drops its code.ts call|F6 install from a draft (installMindStoneSkill) calls code.ts|${A}|  const files = readSkillFilesDir(join(draftsDir, skillId, SKILL_FILES_DIRNAME), { expect: loaded.skill.artifact.files ?? [] });|  const files = checkSkillFileSet([]);
a second path in the gateway: resolvePath|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|export function mutantListSkillFiles(skillDir: string): string[] { return readdirSync(resolvePath(skillDir, "files")); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
a second path in the gateway: join|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|export function mutantListSkillFiles(skillDir: string): string[] { return readdirSync(join(skillDir, "files")); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
a second path in the gateway: path.posix.join|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|export function mutantListSkillFiles(skillDir: string): string[] { return readdirSync(process.getBuiltinModule("node:path").posix.join(skillDir, "files")); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
a second path in the gateway: a template literal|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|export function mutantListSkillFiles(skillDir: string): string[] { return readdirSync(\`\${skillDir}/files\`); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
a second path in the gateway: a template literal into the folder|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|export function mutantReadSkillFile(skillDir: string, name: string): string { return readFileSync(\`\${skillDir}/files/\${name}\`, "utf8"); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
a second path in the gateway: concatenation|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|export function mutantListSkillFiles(skillDir: string): string[] { return readdirSync(skillDir + "/files"); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
a second path in the gateway: a neutral name (listFolder)|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|export function listFolder(dir: string): string[] { return readdirSync(resolvePath(dir, "files")); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
a second path in the gateway: the folder name in a constant|F6 nothing outside the listed paths touches a skill's files folder|${G}|/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */|const SUB = "files";\nexport function listSub(dir: string): string[] { return readdirSync(join(dir, SUB)); }\n/** The running gateway's skill-files mirror for the sandbox (#403), so an admin's install shows at once. */
skill_load points at an unpublished copy|F5 not published: no path given|packages/mindstone-core/src/skills/load-tool.ts|available: Boolean(root && options.files?.isPublished?.(wanted, skillFilesFingerprint(skillMarkdown, manifest)))|available: Boolean(root)
EOT

# Mutants named "linux: ..." change what only Linux does (entries named through the open folder); elsewhere
# they are skipped, counted, and listed, never counted as kills.
FD_RELATIVE=0
[[ -d /proc/self/fd ]] && FD_RELATIVE=1
killed=0
matched=0
skipped=()
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  # MUTANT_ONLY=<text>: only the mutants whose name contains it (to re-check one after a fix).
  anchors_only || [[ -z "${MUTANT_ONLY:-}" || "${name}" == *"${MUTANT_ONLY}"* ]] || continue
  matched=$((matched + 1))
  if ! anchors_only && [[ "${name}" == linux:* && "${FD_RELATIVE}" == 0 ]]; then skipped+=("${name}"); echo "SKIPPED (Linux only): ${name}"; continue; fi
  # The check named must exist, exactly, in the clean run: a mutant can't be killed by a name that isn't one.
  if ! anchors_only && ! grep -qxF "PASS ${expect}" "${WORK}/clean.log"; then broken+=("${name} (no check is named exactly: ${expect})"); continue; fi
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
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
  elif ! run_completed; then
    survived+=("${name} (the smoke didn't run to its end, so nothing counts as a kill)")
    echo "NOT KILLED (incomplete run): ${name}: $(tail -3 "${WORK}/smoke.log" | tr '\n' ' ' | cut -c1-200)"
  elif failed_by_name "${expect}"; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
  now_left="$(leftovers)"
  if [[ "${now_left}" != "${BEFORE_LEFTOVERS}" ]]; then
    broken+=("${name} (left something behind: $(comm -13 <(printf '%s\n' "${BEFORE_LEFTOVERS}" | sort) <(printf '%s\n' "${now_left}" | sort) | tr '\n' ' '))")
    echo "LEFT BEHIND: ${name}"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish skill-files "exactly once"; fi
if [[ "${matched}" -eq 0 ]]; then echo "no mutant matched${MUTANT_ONLY:+ MUTANT_ONLY=${MUTANT_ONLY}}"; exit 1; fi
# The full set is pinned: a mutant lost from the list (an edit, a bad merge) fails the check.
EXPECTED_MUTANTS=79
[[ -n "${MUTANT_ONLY:-}" || ${matched} -eq ${EXPECTED_MUTANTS} ]] || { echo "expected ${EXPECTED_MUTANTS} mutants, ran ${matched}"; exit 1; }
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Skill files mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
if [[ ${#skipped[@]} -gt 0 ]]; then printf 'SKIPPED (Linux only): %s\n' "${skipped[@]}"; fi
echo "Skill files mutation check passed: all ${killed} mutants killed by name${skipped[0]:+, ${#skipped[@]} skipped here (Linux only)}."
