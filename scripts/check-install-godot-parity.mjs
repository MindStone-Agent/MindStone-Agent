// Static check for Godot in the sandbox image (#443, #449, #656), for machines without PowerShell
// (scripts/test-install-godot-rules.ps1 runs the ps1's own rules where pwsh is):
//   Y1-Y16  install-stack.ps1's -WithGodot/-WithoutGodot hold to install-stack.sh's --with-godot/--without-godot: the
//           flags, the refusals word for word, the version pattern (also sandbox/install-godot.sh's), the .env key and
//           Compose's environment, the order (settled before anything is written), the pinned version, the failed
//           build's error line, uninstall, the README, -WithGodot running on Windows (and a stored version refused
//           with it once it is refused), the "(was ...)" line, a .env line in a form the installers don't read; and
//           the doctor asks the same /usr/local/bin/godot that sandbox/install-godot.sh links (Y15).
//   PG1     sandbox/godot-sha512.txt only grows: every pin line at every release tag (vX.Y.Z or vX.Y.Z-pre) is at the
//           head, byte for byte, and each name such a line pins is on exactly one head line, so each release keeps
//           every Godot version an earlier release pinned. A release tag with no pin file pins nothing. Other v* tags
//           are ignored, and said. No release tag at all fails (fetch the tags), and so does a git that fails.
//   node scripts/check-install-godot-parity.mjs            checks the tree
//   node scripts/check-install-godot-parity.mjs --selftest also shows each check failing on a broken copy, PG1 on
//                                                          synthetic pin texts, and PG1's tag legs on real temporary
//                                                          git repositories (made under the temp folder, removed)
// Prints one line per check; exit 1 when one fails. Ends with "Install Godot parity check passed." only when it
// reached its end.
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const read = (path) => readFileSync(join(root, path), "utf8");
const SH = read("install-stack.sh");
const PS = read("install-stack.ps1");
const README = read("README.md");
const PINS = read("sandbox/godot-sha512.txt");
const INSTALL_GODOT = read("sandbox/install-godot.sh");
const DOCTOR = read("packages/mindstone-core/src/doctor/doctor.ts");
const PIN_FILE = "sandbox/godot-sha512.txt";

const order = (text, needles) => {
  let at = -1;
  for (const needle of needles) {
    const next = text.indexOf(needle, at + 1);
    if (next < 0 || next <= at) return false;
    at = next;
  }
  return true;
};
const block = (text, start, end) => {
  const from = text.indexOf(start);
  if (from < 0) return "";
  const to = text.indexOf(end, from + start.length);
  return to < 0 ? "" : text.slice(from, to);
};
const PIN_LINE = /^[0-9a-f]{128} {2}[A-Za-z0-9._-]+$/;
const pinLines = (text) => text.split("\n").filter((line) => PIN_LINE.test(line));

function checks(sh, ps, readme = README, pins = PINS, installGodot = INSTALL_GODOT, doctor = DOCTOR) {
  const results = [];
  const add = (name, ok) => results.push({ name, ok: Boolean(ok) });
  add("Y1 both take the two flags, in their help and their parsing", sh.includes("  --with-godot          Build the sandbox image with Godot") && sh.includes("  --without-godot       Build the sandbox image without Godot again") && sh.includes("      --with-godot) with_godot=1; shift ;;") && sh.includes("      --without-godot) without_godot=1; shift ;;") && ps.includes("  -WithGodot          Build the sandbox image with Godot") && ps.includes("  -WithoutGodot       Build the sandbox image without Godot again") && ps.includes("        [switch]$WithGodot,\n        [switch]$WithoutGodot,"));
  add("Y2 both refuse combining the flags, each with its own names", sh.includes("--with-godot and --without-godot can't be combined.") && ps.includes("-WithGodot and -WithoutGodot can't be combined."));
  add("Y3 both refuse uninstall with the Godot flags, saying the choice stays", sh.includes("--uninstall can't be combined with --with-godot or --without-godot (the Godot choice stays in .env for a reinstall).") && ps.includes("-Uninstall can't be combined with -WithGodot or -WithoutGodot (the Godot choice stays in .env for a reinstall)."));
  const shRe = /^GODOT_VERSION_RE='([^'\n]*)'$/m.exec(sh)?.[1];
  const igRe = /^VERSION_RE='([^'\n]*)'$/m.exec(installGodot)?.[1];
  const psRe = /function Test-GodotVersion\(\[string\]\$Version\) \{\n\s+return \(\$Version -cmatch '\\A([^'\n]*)\\z'\)/.exec(ps)?.[1];
  add("Y4 both check a stored version with sandbox/install-godot.sh's own pattern", Boolean(shRe) && shRe === igRe && shRe.startsWith("^") && shRe.endsWith("$") && psRe === shRe.slice(1, -1) && sh.includes('[[ "${godot_version}" =~ ${GODOT_VERSION_RE} ]] ||') && ps.includes("if (-not (Test-GodotVersion $godotVersion)) {"));
  const dcBlock = block(sh, "dc() {", "\n}\n");
  const composeEnv = ps.split("$ComposeEnvPattern = ")[1]?.split("\n")[0] ?? "";
  add("Y5 both write and clear MINDSTONE_GODOT_VERSION, and keep it out of Compose's environment", sh.includes('if [[ -n "${godot_version}" ]]; then env_set "${ENV_FILE}" MINDSTONE_GODOT_VERSION <<<"${godot_version}"; else env_unset "${ENV_FILE}" MINDSTONE_GODOT_VERSION; fi') && ps.includes("if ($godotVersion) { Write-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION' $godotVersion } else { Clear-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION' }") && /[|\s]MINDSTONE_GODOT_VERSION\) unset\+=/.test(dcBlock) && /[|(]MINDSTONE_GODOT_VERSION[|)]/.test(composeEnv));
  add("Y6 both settle Godot before anything is written", order(sh, ['godot_stored="$(env_get "${ENV_FILE}" MINDSTONE_GODOT_VERSION)"', "fail \"MINDSTONE_GODOT_VERSION in ${ENV_FILE}", "\n  make_install_dir\n", 'env_set "${ENV_FILE}" MINDSTONE_GODOT_VERSION']) && order(ps, ["$godotStored = Get-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION'", "Exit-Install \"MINDSTONE_GODOT_VERSION in $($S.EnvFile)", "\n        Initialize-InstallDir\n", "Write-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION' $godotVersion"]));
  const shPinned = /^GODOT_PINNED_VERSION="([^"\n]*)"$/m.exec(sh)?.[1];
  const psPinned = /^ {4}\$GodotPinnedVersion = '([^'\n]*)'$/m.exec(ps)?.[1];
  const names = new Set(pinLines(pins).map((line) => line.slice(130)));
  add(`Y7 both store the same pinned version (${shPinned}), and ${PIN_FILE} pins it for x86_64 and arm64`, Boolean(shPinned) && shPinned === psPinned && new RegExp(shRe ?? "^$").test(shPinned) && names.has(`Godot_v${shPinned}-stable_linux.x86_64.zip`) && names.has(`Godot_v${shPinned}-stable_linux.arm64.zip`) && sh.includes('godot_version="${GODOT_PINNED_VERSION}"') && ps.includes("$godotVersion = $GodotPinnedVersion"));
  add("Y8 both say where a stored version came from and how to remove it, and refuse one that isn't a version", sh.includes("(MINDSTONE_GODOT_VERSION in ${ENV_FILE}, from an earlier run; --without-godot removes it)") && ps.includes("(MINDSTONE_GODOT_VERSION in $($S.EnvFile), from an earlier run; -WithoutGodot removes it)") && sh.includes("(from an earlier run; --without-godot removes it) isn't a Godot version, as 4.8 or 4.8.1. Nothing was changed.") && ps.includes("(from an earlier run; -WithoutGodot removes it) isn't a Godot version, as 4.8 or 4.8.1. Nothing was changed."));
  const failFn = block(sh, "fail() {", "\n}\n");
  add("Y9 both add the Godot note to a failed build's error line, naming the version, .env and the way back", failFn.includes('%s%s\\n\' "$*" "${FAIL_NOTE}"') && order(sh, ['  local godot_stored_shown="Godot ${godot_stored}"\n  [[ "${godot_stored}" =~ ${GODOT_VERSION_RE} ]] || godot_stored_shown="a value that isn\'t a version"\n', 'FAIL_NOTE=" The sandbox image was being built with Godot ${godot_version}; .env keeps ${godot_stored_shown} from an earlier run (MINDSTONE_GODOT_VERSION in ${ENV_FILE}). If Godot\'s download or its checksum failed, run the installer again with --without-godot to build without Godot."', 'FAIL_NOTE=" The sandbox image was being built with Godot ${godot_version} (--with-godot); .env keeps no Godot choice from this run. If Godot\'s download or its checksum failed, run the installer again without --with-godot."', '  dc build || fail "docker compose build failed (see above). Run this again."\n  FAIL_NOTE=""\n']) && order(ps, ["            $godotStoredShown = \"Godot $godotStored\"\n            if (-not (Test-GodotVersion $godotStored)) { $godotStoredShown = \"a value that isn't a version\" }\n", "$godotNote = \" The sandbox image was being built with Godot $godotVersion; .env keeps $godotStoredShown from an earlier run (MINDSTONE_GODOT_VERSION in $($S.EnvFile)). If Godot's download or its checksum failed, run the installer again with -WithoutGodot to build without Godot.\"", "$godotNote = \" The sandbox image was being built with Godot $godotVersion (-WithGodot); .env keeps no Godot choice from this run. If Godot's download or its checksum failed, run the installer again without -WithGodot.\"", "Exit-Install \"docker compose build failed (exit code $code). See the output above; then run this again.$godotNote\""]));
  add("Y10 ps1: -WithGodot runs on Windows (its refusal is empty, checked right after -Help, and a stored version is refused with it unless -WithoutGodot)", ps.includes("    $WithGodotRefusal = ''\n") && order(ps, ["        if ($Help) {\n            Show-Usage\n            return\n        }\n", "        if ($WithGodot -and $WithGodotRefusal) { Exit-Install $WithGodotRefusal }", "$checked = Resolve-InstallDir $given", "if (-not $uninstallMode) { $godotStored = Get-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION' }\n", "        if ($WithGodotRefusal -and -not $WithoutGodot -and $godotStored) { Exit-Install \"$WithGodotRefusal MINDSTONE_GODOT_VERSION is set in $($S.EnvFile): run with -WithoutGodot to remove it.\" }\n", "        if ($WithGodot) {\n"]));
  add("Y11 neither reads a shell variable for Godot", !/\$\{?MINDSTONE_GODOT_VERSION/.test(sh.split("main() {")[1] ?? "") && !ps.includes("$env:MINDSTONE_GODOT_VERSION"));
  const shUninstall = block(sh, 'if [[ "${uninstall}" == "1" ]]; then', "    exit 0\n");
  // The uninstall block itself (the first "if ($uninstallMode) {" is -UsersAgents' one-line refusal).
  const psUninstall = block(ps, "\n        if ($uninstallMode) {\n", "            return\n");
  add("Y12 both uninstalls leave the Godot choice in .env", shUninstall.length > 0 && psUninstall.length > 0 && !shUninstall.includes("MINDSTONE_GODOT_VERSION") && !psUninstall.includes("MINDSTONE_GODOT_VERSION"));
  add("Y13 README names both installers' Godot flags", ["`--with-godot`", "`--without-godot`", "`-WithGodot`", "`-WithoutGodot`"].every((flag) => readme.includes(flag)));
  add("Y14 both say which stored version --with-godot replaces (only a different one, and only a version by name)", sh.includes('    if [[ -n "${godot_stored}" && "${godot_stored}" != "${godot_version}" ]]; then\n      if [[ "${godot_stored}" =~ ${GODOT_VERSION_RE} ]]; then\n        godot_line="Godot in the sandbox: ${godot_version} (was ${godot_stored}; --with-godot)"\n      else\n        godot_line="Godot in the sandbox: ${godot_version} (was a value that isn\'t a version; --with-godot)"') && ps.includes("            if ($godotStored -and $godotStored -cne $godotVersion) {\n                if (Test-GodotVersion $godotStored) {\n                    $godotLine = \"Godot in the sandbox: $godotVersion (was $godotStored; -WithGodot)\"\n                } else {\n                    $godotLine = \"Godot in the sandbox: $godotVersion (was a value that isn't a version; -WithGodot)\""));
  const shLink = /^LINK_PATH="\$\{GODOT_LINK_PATH:-([^}"\n]+)\}"$/m.exec(installGodot)?.[1];
  const doctorLink = /^export const SANDBOX_GODOT_LINK = "([^"\n]+)";$/m.exec(doctor)?.[1];
  add(`Y15 the doctor runs the image's own link by its path (${doctorLink}), sandbox/install-godot.sh's LINK_PATH`, Boolean(shLink) && shLink === doctorLink && doctor.includes("export const SANDBOX_GODOT_COMMAND = `if [ -e ${SANDBOX_GODOT_LINK} ] || [ -L ${SANDBOX_GODOT_LINK} ]; then exec ${SANDBOX_GODOT_LINK} --version; fi; echo ${SANDBOX_GODOT_NONE}; exit 127`;") && doctor.includes("if (exit === 127 && output.trim() === SANDBOX_GODOT_NONE) return { ok: true, version: null };"));
  const FORMS = ["an export line (export MINDSTONE_GODOT_VERSION=...)", "an indented line (spaces before MINDSTONE_GODOT_VERSION)", "a colon in place of = (MINDSTONE_GODOT_VERSION: ...)", "spaces around = (MINDSTONE_GODOT_VERSION = ...)"];
  const ODD = ", a form this installer doesn't read but Docker Compose does. Write it as MINDSTONE_GODOT_VERSION=<version> at the start of its line, or delete that line. Nothing was changed.";
  add("Y16 both refuse a MINDSTONE_GODOT_VERSION line in a form they don't read, naming the form, before the stored value is read", sh.includes("grep -E '^[[:space:]]*(export[[:space:]]+)?MINDSTONE_GODOT_VERSION[[:space:]]*[=:]' \"${ENV_FILE}\" 2>/dev/null | grep -Ev '^MINDSTONE_GODOT_VERSION='") && ps.includes("$line -cmatch '\\A\\s*(export\\s+)?MINDSTONE_GODOT_VERSION\\s*[=:]' -and -not $line.StartsWith('MINDSTONE_GODOT_VERSION=', [StringComparison]::Ordinal)") && FORMS.every((form) => sh.includes(`godot_form="${form}"`) && ps.includes(`$godotForm = '${form}'`)) && order(sh, [`is written as \${godot_form}${ODD}`, 'godot_stored="$(env_get "${ENV_FILE}" MINDSTONE_GODOT_VERSION)"']) && order(ps, [`is written as $godotForm${ODD}`, "$godotStored = Get-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION'"]));
  return results;
}

/**
 * PG1 for one release: every pin line at the tag is at the head, unchanged, and each name the tag pins is on exactly
 * one head line (sandbox/install-godot.sh refuses a name pinned twice). TAG_TEXT null: the tag has no pin file.
 */
function pinsGrow(tag, tagText, headText) {
  if (tagText === null) return { name: `PG1 ${tag} has no pin file: nothing pinned there`, ok: true };
  const headLines = pinLines(headText);
  const head = new Set(headLines);
  const tagLines = pinLines(tagText);
  const missing = tagLines.filter((line) => !head.has(line)).map((line) => line.slice(130));
  const twice = [...new Set(tagLines.map((line) => line.slice(130)))].filter((name) => headLines.filter((line) => line.slice(130) === name).length > 1);
  const problems = [...(missing.length ? [`missing or changed: ${missing.join(", ")}`] : []), ...(twice.length ? [`on more than one head line: ${twice.join(", ")}`] : [])];
  return { name: `PG1 every pin line at ${tag} is at the head, each name once${problems.length ? ` (${problems.join("; ")})` : ""}`, ok: problems.length === 0 && tagLines.length > 0 };
}

/** A release tag: vX.Y.Z, with an optional -pre part. Any other tag (vendor-x, v2-snapshot) isn't a release. */
const RELEASE_TAG = /^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$/;
function git(args, cwd = root) {
  return execFileSync("git", ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", ...args], { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
}
// The tag's pin file, or null when the tag has none. A git that fails throws: it isn't read as "no pin file".
function pinsAt(tag, cwd = root) {
  const listed = git(["ls-tree", "--name-only", tag, "--", PIN_FILE], cwd).trim();
  return listed === PIN_FILE ? git(["show", `${tag}:${PIN_FILE}`], cwd) : null;
}
/**
 * PG1 over a repository: every release tag's pins against HEAD_TEXT. Its lines, a summary last; a git that fails throws.
 * Other tags starting with v are named as ignored. No release tag at all fails.
 */
function pinsGrowAt(cwd, headText) {
  const tags = git(["tag", "-l"], cwd).split("\n").filter(Boolean);
  const releases = tags.filter((tag) => RELEASE_TAG.test(tag));
  const ignored = tags.filter((tag) => tag.startsWith("v") && !RELEASE_TAG.test(tag));
  const results = [];
  if (ignored.length) results.push({ name: `PG1 ignored, not release tags (vX.Y.Z[-pre]): ${ignored.join(", ")}`, ok: true });
  if (releases.length === 0) return [...results, { name: "PG1 a release tag (vX.Y.Z[-pre]) to compare with: none found; fetch the tags (git fetch --tags)", ok: false }];
  let withPins = 0;
  for (const tag of releases) {
    const text = pinsAt(tag, cwd);
    if (text !== null) withPins += 1;
    const result = pinsGrow(tag, text, headText);
    if (!result.ok) results.push(result);
  }
  const bad = results.filter((result) => !result.ok).length;
  results.push({ name: `PG1 ${PIN_FILE} only grows: ${releases.length} release tags read, ${withPins} with a pin file${bad ? `, ${bad} with a pin missing at the head` : ", every pin of theirs at the head, each name once"}`, ok: bad === 0 });
  return results;
}

let failed = 0;
const say = ({ name, ok }) => {
  console.log(`${ok ? "ok" : "FAIL"} ${name}`);
  if (!ok) failed += 1;
};
for (const result of checks(SH, PS)) say(result);
try {
  for (const result of pinsGrowAt(root, PINS)) say(result);
} catch (error) {
  say({ name: `PG1 the release tags and their pin files can be read with git (${String(error?.message ?? error).split("\n")[0]})`, ok: false });
}

if (process.argv.includes("--selftest")) {
  // Each broken copy must fail the check named for it (by its start), or the check can't fail.
  const breaks = [
    ["ps", "-WithoutGodot not a parameter", (s) => s.replace("        [switch]$WithGodot,\n        [switch]$WithoutGodot,\n", "        [switch]$WithGodot,\n"), "Y1 "],
    ["ps", "the combine refusal reworded", (s) => s.replace("-WithGodot and -WithoutGodot can't be combined.", "Choose -WithGodot or -WithoutGodot."), "Y2 "],
    ["sh", "the uninstall refusal no longer names the Godot flags", (s) => s.replace("--uninstall can't be combined with --with-godot or --without-godot (the Godot choice stays in .env for a reinstall).", "--uninstall takes no other flag."), "Y3 "],
    ["ps", "the ps1 pattern takes leading zeros", (s) => s.replace("-cmatch '\\A(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)(\\.(0|[1-9][0-9]*))?\\z'", "-cmatch '\\A[0-9]+\\.[0-9]+(\\.[0-9]+)?\\z'"), "Y4 "],
    ["sh", "the key reaches Compose from the shell", (s) => s.replace(" | \\\n        MINDSTONE_GODOT_VERSION) unset+=", ") unset+="), "Y5 "],
    ["ps", "the stored version read after the install folder is made", (s) => s.replace("        if (-not $uninstallMode) { $godotStored = Get-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION' }\n", "").replace("        Initialize-InstallDir\n", "        Initialize-InstallDir\n        $godotStored = Get-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION'\n"), "Y6 "],
    ["ps", "the ps1 pins another version", (s) => s.replace("    $GodotPinnedVersion = '4.8'", "    $GodotPinnedVersion = '4.9'"), "Y7 "],
    ["pins", "the pin file lost its arm64 line", (s) => s.split("\n").filter((line) => !line.endsWith("_linux.arm64.zip")).join("\n"), "Y7 "],
    ["sh", "the stored version's source reworded", (s) => s.replace("(MINDSTONE_GODOT_VERSION in ${ENV_FILE}, from an earlier run; --without-godot removes it)", "(from .env)"), "Y8 "],
    ["ps", "the Godot note left off the build's error line", (s) => s.replace("then run this again.$godotNote\"", "then run this again.\""), "Y9 "],
    ["sh", "fail() drops the note", (s) => s.replace("%s%s\\n' \"$*\" \"${FAIL_NOTE}\"", "%s\\n' \"$*\""), "Y9 "],
    ["ps", "-WithGodot refused on Windows", (s) => s.replace("    $WithGodotRefusal = ''\n", "    $WithGodotRefusal = 'Godot in the sandbox image is not supported on Windows yet.'\n"), "Y10 "],
    ["ps", "a session variable read for Godot", (s) => s.replace("{ $godotStored = Get-EnvValue $S.EnvFile 'MINDSTONE_GODOT_VERSION' }", "{ $godotStored = $env:MINDSTONE_GODOT_VERSION }"), "Y11 "],
    ["sh", "uninstall clears the Godot choice", (s) => s.replace('    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_ID\n    cat <<MSG', '    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_ID\n    env_unset "${ENV_FILE}" MINDSTONE_GODOT_VERSION\n    cat <<MSG'), "Y12 "],
    ["readme", "the README leaves out -WithoutGodot", (s) => s.replaceAll("`-WithoutGodot`", "`-NoGodot`"), "Y13 "],
    ["ps", "the ps1 doesn't say which version -WithGodot replaces", (s) => s.replace("$godotLine = \"Godot in the sandbox: $godotVersion (was $godotStored; -WithGodot)\"", "$godotLine = \"Godot in the sandbox: $godotVersion (-WithGodot)\""), "Y14 "],
    ["ps", "the failed build's note prints a stored value that isn't a version", (s) => s.replace("if (-not (Test-GodotVersion $godotStored)) { $godotStoredShown = \"a value that isn't a version\" }", "if ($false) { $godotStoredShown = \"a value that isn't a version\" }"), "Y9 "],
    ["ps", "a stored version not refused when -WithGodot is", (s) => s.replace("        if ($WithGodotRefusal -and -not $WithoutGodot -and $godotStored) { Exit-Install \"$WithGodotRefusal MINDSTONE_GODOT_VERSION is set in $($S.EnvFile): run with -WithoutGodot to remove it.\" }\n", ""), "Y10 "],
    ["doctor", "the doctor asks a godot found on PATH", (s) => s.replace('export const SANDBOX_GODOT_LINK = "/usr/local/bin/godot";', 'export const SANDBOX_GODOT_LINK = "godot";'), "Y15 "],
    ["installgodot", "the image links Godot somewhere else", (s) => s.replace('LINK_PATH="${GODOT_LINK_PATH:-/usr/local/bin/godot}"', 'LINK_PATH="${GODOT_LINK_PATH:-/usr/bin/godot}"'), "Y15 "],
    ["ps", "the ps1 reads an export line of the key without refusing it", (s) => s.replace("$line -cmatch '\\A\\s*(export\\s+)?MINDSTONE_GODOT_VERSION\\s*[=:]'", "$line -cmatch '\\A\\s*MINDSTONE_GODOT_VERSION\\s*[=:]'"), "Y16 "],
  ];
  for (const [which, what, transform, expected] of breaks) {
    const sh = which === "sh" ? transform(SH) : SH;
    const ps = which === "ps" ? transform(PS) : PS;
    const readme = which === "readme" ? transform(README) : README;
    const pins = which === "pins" ? transform(PINS) : PINS;
    const installGodot = which === "installgodot" ? transform(INSTALL_GODOT) : INSTALL_GODOT;
    const doctor = which === "doctor" ? transform(DOCTOR) : DOCTOR;
    if (sh === SH && ps === PS && readme === README && pins === PINS && installGodot === INSTALL_GODOT && doctor === DOCTOR) {
      console.log(`FAIL selftest: "${what}" changed nothing (its text isn't in the ${which})`);
      failed += 1;
      continue;
    }
    const broken = checks(sh, ps, readme, pins, installGodot, doctor).filter((result) => !result.ok).map((result) => result.name);
    const named = broken.some((name) => name.startsWith(expected));
    console.log(`${named ? "ok" : "FAIL"} selftest: ${what} fails "${named ? broken.find((name) => name.startsWith(expected)) : expected}"`);
    if (!named) failed += 1;
  }
  // PG1 on synthetic tag contents: the head's own pins as the tag's, with the head then losing one version, a hash
  // changed at the head, or the tag pinning a version the head doesn't; a tag with no pin file passes; and a tag that
  // pins exactly what the head does passes.
  const head = PINS;
  const lines = pinLines(head);
  const dropOne = head.split("\n").filter((line) => line !== lines[0]).join("\n");
  const changed = head.replace(lines[0], `${lines[0].slice(0, 127)}${lines[0][127] === "0" ? "1" : "0"}${lines[0].slice(128)}`);
  const extraTag = `${head}\n${"a".repeat(128)}  Godot_v4.7-stable_linux.x86_64.zip\n`;
  const twiceAtHead = `${head}\n${"c".repeat(128)}  ${lines[0].slice(130)}\n`;
  const pg = [
    ["a version dropped at the head", pinsGrow("v9.9.9", head, dropOne), false],
    ["a pinned hash changed at the head", pinsGrow("v9.9.9", head, changed), false],
    ["the tag pins a version the head doesn't", pinsGrow("v9.9.9", extraTag, head), false],
    ["a name the tag pins on a second head line too", pinsGrow("v9.9.9", head, twiceAtHead), false],
    ["a tag with pins identical to the head's", pinsGrow("v9.9.9", head, head), true],
    ["a tag with no pin file", pinsGrow("v9.9.9", null, head), true],
  ];
  for (const [what, result, want] of pg) {
    const right = result.ok === want;
    console.log(`${right ? "ok" : "FAIL"} selftest: PG1, ${what}: ${want ? "passes" : "fails"} (${result.name})`);
    if (!right) failed += 1;
  }
  // PG1's tag legs on real git repositories, each made fresh under the temp folder and removed: the real tag listing,
  // ls-tree and show, as on the tree. EXPECT "fail": some PG1 line fails, or git throws; "pass": every line passes.
  const v47 = `${"b".repeat(128)}  Godot_v4.7-stable_linux.x86_64.zip`;
  const withV47 = `${head.trimEnd()}\n${v47}\n`;
  const repoCases = [
    // The final release pins 4.7 and its beta doesn't; the head dropped 4.7. Whatever order git sorts them in, the
    // final release is read.
    ["v9.0.0-beta and v9.0.0, the final release pins a version the head dropped", [[withV47, ["v9.0.0"]], [head, ["v9.0.0-beta"]]], head, "fail", "v9.0.0 is at the head"],
    ["a vendor-x tag beside a release whose pins the head keeps", [[head, ["v9.0.0", "vendor-x"]]], head, "pass", "ignored, not release tags (vX.Y.Z[-pre]): vendor-x"],
    ["a release tag on a blob", [[head, ["v9.0.0"]], ["blob", ["v9.1.0"]]], head, "fail", null],
    ["no tags at all", [[head, []]], head, "fail", "none found"],
  ];
  for (const [what, commits, headText, want, says] of repoCases) {
    const dir = mkdtempSync(join(tmpdir(), "mindstone-godot-pins-"));
    let outcome = "pass";
    let lines2 = [];
    try {
      const g = (args) => git(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "init.defaultBranch=main", ...args], dir);
      g(["init", "-q"]);
      mkdirSync(join(dir, "sandbox"));
      for (const [pins, tags] of commits) {
        if (pins === "blob") {
          writeFileSync(join(dir, "blob.txt"), "not a tree\n");
          const blob = g(["hash-object", "-w", "blob.txt"]).trim();
          for (const tag of tags) g(["tag", tag, blob]);
          continue;
        }
        writeFileSync(join(dir, PIN_FILE), pins);
        g(["add", PIN_FILE]);
        g(["commit", "-q", "--allow-empty", "-m", "pins"]);
        for (const tag of tags) g(["tag", tag]);
      }
      lines2 = pinsGrowAt(dir, headText);
      if (lines2.some((line) => !line.ok)) outcome = "fail";
    } catch (error) {
      outcome = "fail";
      lines2 = [{ name: `git failed: ${String(error?.message ?? error).split("\n")[0]}`, ok: false }];
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
    const shown = lines2.map((line) => line.name).join(" | ");
    const right = outcome === want && (says === null || shown.includes(says));
    console.log(`${right ? "ok" : "FAIL"} selftest: PG1 on a real repository, ${what}: ${want === "pass" ? "passes" : "fails"} (${shown.slice(0, 300)})`);
    if (!right) failed += 1;
  }
}

if (failed > 0) {
  console.log(`${failed} Godot parity check(s) failed.`);
  process.exit(1);
}
console.log("Install Godot parity check passed.");
