#!/usr/bin/env bash
# The godot built-in skill (#443, #449): packages/mindstone-core/src/skills/godot.ts. No model, no Godot. Checks:
#   S1 it is a built-in with text, plain ASCII, within its limit, and ships no files (so the per-turn decision of
#      files-mirror.ts is not triggered); its catalog line is never cut and says nothing of an owner
#   S2 a fresh install has it installed and off, qa the only one on; Enable turns it on (and the skill loads); a persona's
#      list brings it on; it is not one of the skills earlier releases turned on (PRE_462_DEFAULT_SKILL_IDS)
#   S3 every command the smokes run (scripts/lib/godot-checks.sh) is in the text, word for word; every godot command in
#      the text but --version is headless
#   S4 the reading rules: the exit code is not the verdict, the summary lines, the error lines, the class_names message,
#      a parse error that still prints All tests passed
#   S5 when to import, and not with the editor open        S6 where it runs, the --with-godot/-WithGodot message, no installing
#   S7 the asset and licence rule                           S8 the GUT idioms, wait_frames named as deprecated
# GODOT_SKILL_TEXT_FILE=<file> replaces the text for S3 to S8 (the mutation check removes a rule from a copy of it).
# GODOT_CORE_DIST=<path to a copy of core's dist/index.js> runs the checks on that copy (the mutation check breaks one).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/godot-checks.sh
source "${SCRIPT_DIR}/lib/godot-checks.sh"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-godot-skill-smoke.XXXXXX")"
cleanup() {
  local rc=$?
  rm -rf "${TEMP}"
  if [[ "${completed:-}" != 1 ]]; then echo "FAIL: the smoke stopped before its end" >&2; exit $(( rc == 0 ? 1 : rc )); fi
}
trap cleanup EXIT
cd "${PROJECT_ROOT}"
echo "== Godot skill smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi

TEMP="${TEMP}" GODOT_CMDS="$(printf '%s\n' "${GODOT_CMD_VERSION}" "${GODOT_CMD_IMPORT}" "${GODOT_CMD_QUIT}" "${GODOT_CMD_CHECK_ONLY}" "${GODOT_CMD_GUT}")" GODOT_SKILL_TEXT_FILE="${GODOT_SKILL_TEXT_FILE:-}" GODOT_CORE_DIST="${GODOT_CORE_DIST:-}" node --input-type=module <<'JS'
import fs from "node:fs";
import path from "node:path";
const core = await import(process.env.GODOT_CORE_DIST || "./packages/mindstone-core/dist/index.js");
let failed = 0;
const check = (id, what, ok, detail = "") => {
  if (ok) console.log(`PASS: ${id} ${what}`);
  else { failed = 1; console.log(`FAIL: ${id} ${what}${detail ? `: ${String(detail).slice(0, 300)}` : ""}`); }
};
const builtins = core.builtinMindStoneSkills();
const godot = builtins.find((b) => b.artifact.id === "godot");
const real = godot?.skillMarkdown ?? "";
const text = process.env.GODOT_SKILL_TEXT_FILE ? fs.readFileSync(process.env.GODOT_SKILL_TEXT_FILE, "utf8") : real;

// S1
check("S1", "godot is a built-in with its text", Boolean(godot && godot.artifact.origin === "builtin" && godot.artifact.version && real.length > 2000), JSON.stringify(godot?.artifact));
check("S1", "its text is plain ASCII and within GODOT_SKILL_MARKDOWN_LIMIT", /^[\x09\x0a\x20-\x7e]*$/.test(real) && real.length <= core.GODOT_SKILL_MARKDOWN_LIMIT && core.GODOT_SKILL_MARKDOWN_LIMIT <= 6000, String(real.length));
check("S1", "it ships no files, so files-mirror's per-turn decision is not triggered", godot && !("files" in godot.artifact) && !godot.files, JSON.stringify(Object.keys(godot ?? {})));
const line = godot ? core.renderMindStoneSkillCatalogEntry(godot.artifact) : "";
check("S1", "its catalog line is never cut, has 1 to 5 when-to-use lines within the limits, and says nothing of an owner",
  !line.includes("...") && godot.artifact.description.length <= core.SKILL_CATALOG_DESCRIPTION_MAX_CHARS && godot.artifact.whenToUse.length >= 1 && godot.artifact.whenToUse.length <= core.SKILL_CATALOG_WHEN_MAX_LINES
  && godot.artifact.whenToUse.every((w) => w.length <= core.SKILL_CATALOG_WHEN_MAX_CHARS) && !/\bthe owner\b|\bowner's\b/i.test([godot.artifact.description, ...godot.artifact.whenToUse].join(" ")), line);
check("S1", "its safety notes carry the licence, no-install and no-false-pass rules", ["--with-godot", "-WithGodot", "licence", "Do not claim a pass"].every((w) => godot.artifact.safetyNotes.join(" | ").includes(w)), JSON.stringify(godot.artifact.safetyNotes));
check("S1", "skill_describe says what it needs", ["install-stack.sh --with-godot", "install-stack.ps1 -WithGodot"].every((w) => (core.BUILTIN_SKILL_NEEDS.godot ?? []).join(" ").includes(w)), JSON.stringify(core.BUILTIN_SKILL_NEEDS.godot));

// S2
{
  const dir = path.join(process.env.TEMP, "s2"); fs.mkdirSync(dir, { recursive: true });
  const seeded = core.seedDefaultMindStoneSkills(dir, { loadOnDemand: true });
  const resolve = (only) => core.resolveTurnMindStoneSkills(dir, only).skills.map((s) => s.id);
  check("S2", "a fresh install has godot installed and off, with qa the only skill on", seeded.installedOff.includes("godot") && !seeded.installed.includes("godot") && JSON.stringify(resolve()) === '["qa"]', JSON.stringify(seeded));
  check("S2", "a persona's list naming it brings it on", resolve(["qa", "godot"]).includes("godot"), JSON.stringify(resolve(["qa", "godot"])));
  const en = core.setMindStoneSkillDisabled(dir, "godot", false);
  check("S2", "Enable turns it on, and its text is the built-in's", en.ok && resolve().includes("godot") && fs.readFileSync(path.join(dir, "godot", "SKILL.md"), "utf8").trim() === real.trim(), JSON.stringify(en));
  check("S2", "it is not one of the skills earlier releases turned on", !core.PRE_462_DEFAULT_SKILL_IDS.includes("godot"));
}

// S3
const cmds = process.env.GODOT_CMDS.split("\n").filter(Boolean);
check("S3", "every command the smokes run is in the text, word for word", cmds.length === 5 && cmds.every((c) => text.includes(c)), cmds.filter((c) => !text.includes(c)).join(" | "));
const cmdLines = [...text.matchAll(/`(godot [^`]*)`/g)].map((m) => m[1]);
check("S3", "every godot command in the text but --version is headless, in the project folder", cmdLines.length >= 5 && cmdLines.every((c) => c === "godot --version" || (c.includes("--headless") && c.includes("--path ."))), cmdLines.join(" | "));
// S4
const has = (...w) => w.every((x) => text.includes(x));
check("S4", "the exit code is not the verdict, and Godot and GUT exit 0 on a parse error and on zero tests", has("The exit code is not the verdict", "Godot exits 0 on a parse error", "GUT exits 0 when it ran no tests"));
check("S4", "a pass needs Tests equal to Passing Tests, at least the expected number, All tests passed and the test's name", has("`Tests` equals `Passing Tests`", "at least the number you expect", "\"All tests passed\"", "name of each test"));
check("S4", "no SCRIPT ERROR, ERROR: or Parse Error line, with the grep to run", has("SCRIPT ERROR", "ERROR:", "Parse Error", "grep -nE '^(SCRIPT ERROR|ERROR:)|Parse Error' /tmp/gut.log"));
check("S4", "a parse error in a test script still ends with All tests passed and exit 0", has("A parse error in a test script still ends with \"All tests passed\" and exit 0"));
check("S4", "--quit loads only what the main scene loads", has("`--quit` only loads what the main scene loads"));
check("S4", "report the exact command and the summary lines", has("Report the exact command and the summary lines"));
// S5
check("S5", "import when the class cache is missing or after a class_name script is added or renamed, and say what GUT prints without it", has("global_script_class_cache.cfg", "after you add or rename a script that has a `class_name`", "Some GUT class_names have not been imported"));
check("S5", "do not import with the editor open on the folder", has("the Godot editor is open on this folder, do not import"));
// S6
check("S6", "first step: godot --version; if missing, stop and name --with-godot and -WithGodot", has("Run `godot --version`", "stop and say: Godot is not in this sandbox image", "--with-godot", "-WithGodot"));
check("S6", "it never downloads or installs", has("Do not try to download or install it"));
check("S6", "exports, the editor, a display and audio are not available", has("Exports", "the editor", "audio", "Say so; do not improvise"));
// S7
check("S7", "no unlicensed assets; the source and licence of each asset are recorded", has("not licensed", "record where it came from and its licence"));
// S8
check("S8", "GUT idioms, with wait_frames named as deprecated", has("extends GutTest", "add_child_autofree", "watch_signals", "assert_signal_emitted", "wait_process_frames", "wait_for_signal", "wait_frames is deprecated", "double(Class)"));
check("S8", "a new test must be able to fail", has("A test that cannot fail is not a test"));
check("S8", "the tree is left tidy: .uid files with scripts, nothing under .godot/, logs in /tmp", has(".uid", "nothing under `.godot/`", "/tmp"));

process.exit(failed);
JS
RC=$?
completed=1
[[ "${RC}" == "0" ]] || { echo "FAIL: godot skill smoke test" >&2; exit 1; }
echo "PASS: godot skill smoke test"
