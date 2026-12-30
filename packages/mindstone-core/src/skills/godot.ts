import type { MindStoneSkillDefinition } from "./types.js";

/**
 * The Godot skill (#443, #449): work on a Godot 4 (GDScript) project from the sandbox shell. A built-in, off by default
 * like every built-in but QA. It ships no files: it is text only, so the per-turn decision files-mirror.ts asks of a
 * skill with files is not triggered. If it ever ships a script, that decision comes first.
 *
 * The commands in it are the ones scripts/lib/godot-checks.sh holds and the container smoke runs; scripts/smoke-godot-skill.sh
 * checks that the text and that list agree. Its SKILL.md stays under GODOT_SKILL_MARKDOWN_LIMIT characters, plain ASCII, so
 * it loads in full beside other installed skills (the skills prompt budget is shared, see prompt.ts).
 */
export const GODOT_SKILL_VERSION = "1.0.0";

export const GODOT_SKILL_MARKDOWN_LIMIT = 6_000;

export const GODOT_SKILL: MindStoneSkillDefinition = {
  id: "godot",
  label: "Godot",
  description: "Works on a Godot 4 project from the sandbox: checks its layout, imports it, loads it headless, runs GUT tests and reads the result, with the traps that make a run look green when it is not.",
  whenToUse: [
    "A request to build, change, test or debug a Godot (GDScript) project",
    "Running or adding GUT tests in a Godot project",
    "Checking that a Godot project loads, or what is wrong with a scene or script",
  ],
  outputs: [
    "The change to the project's scripts, scenes and tests",
    "The exact commands that ran and GUT's summary lines",
    "A stated list of what was not run",
  ],
  safetyNotes: [
    "Work only inside the project folder",
    "Don't download or install Godot or any add-on yourself; an Admin adds Godot with install-stack.sh --with-godot (install-stack.ps1 -WithGodot)",
    "Don't edit .godot/, addons/gut/ or the engine-written .uid and .import files by hand",
    "Don't pull unlicensed assets, and record the source and license of any asset you add",
    "Do not claim a pass the output does not show",
  ],
};

export function formatGodotSkillMarkdown(): string {
  return GODOT_SKILL_MARKDOWN;
}

const GODOT_SKILL_MARKDOWN = `# Godot

Work on a Godot 4 (GDScript) project with the shell tool, in the project folder. **The exit code is not the verdict.** Godot exits 0 on a parse error, and GUT exits 0 when it ran no tests, or when a test script failed to load and the rest passed. Read the output.

## 1. Before anything

Run \`godot --version\`. If godot is not found, stop and say: Godot is not in this sandbox image; an Admin adds it by running the installer again with --with-godot (install-stack.ps1: -WithGodot). Do not try to download or install it. If its version differs from the project's \`config/features\` line in project.godot, say so. If the shell tool is not available, say so and stop.

## 2. Layout

- \`project.godot\` is at the root; \`res://\` is that folder. Scenes (.tscn), scripts (.gd), tests in \`tests/\`, add-ons in \`addons/\`.
- One script per class. Give a script a \`class_name\` when another script, a scene or a test names it. Indent with tabs.
- The engine writes a \`.gd.uid\` file next to each script. Commit it with the script. Don't write one by hand.
- \`.godot/\` is a disposable cache and is gitignored. \`addons/gut/\` is vendored: leave it alone.

## 3. Commands

Always headless, always in the project folder. Send output to a file in /tmp and read it from there, for example \`... 2>&1 | tee /tmp/gut.log\`; don't leave logs in the project.

- Import: \`godot --headless --path . --import\`
- Load check (loads the main scene and what it loads): \`godot --headless --path . --quit\`
- Parse check of one script: \`godot --headless --path . --check-only --script res://path/to/script.gd\`
- Tests: \`godot --headless --path . -s addons/gut/gut_cmdln.gd -gexit -gdisable_colors\`
- Narrow a run: add \`-gselect=<part of a file name>\`, \`-gunit_test_name=<part of a test name>\` or \`-gtest=res://tests/test_x.gd\`.

## 4. When to import

GUT does not run in a project that was never imported: it prints "Some GUT class_names have not been imported", runs nothing and exits 0. So import when \`.godot/global_script_class_cache.cfg\` is missing (a fresh clone, or after \`git clean -fdx\`), and after you add or rename a script that has a \`class_name\`. Not before every run. If the owner says the Godot editor is open on this folder, do not import (the editor and the headless run both write \`.godot/\`); say so.

## 5. Reading results

A pass is all of these, from the output:

- \`Tests\` equals \`Passing Tests\`, and is at least the number you expect. No \`Failing Tests\` line, or 0.
- "All tests passed" appears, and the name of each test you wrote or ran is in the output.
- No line starting with \`SCRIPT ERROR\` or \`ERROR:\` and no "Parse Error": run \`grep -nE '^(SCRIPT ERROR|ERROR:)|Parse Error' /tmp/gut.log\`; it must print nothing. A parse error in a test script still ends with "All tests passed" and exit 0, because that script was skipped.
- The import and \`--quit\` logs have no such line either.

\`--quit\` only loads what the main scene loads. A parse error in a test script shows only in a GUT run. Report the exact command and the summary lines; don't report just "tests pass".

## 6. Writing tests (GUT 9)

\`extends GutTest\`, functions named \`test_...\`, one behaviour each. Make nodes with \`add_child_autofree(node)\` or \`autofree(node)\`. For a signal: \`watch_signals(obj)\`, trigger it, \`assert_signal_emitted(obj, "name")\` or \`assert_signal_emitted_with_parameters\`. Wait with \`await wait_process_frames(2)\` or \`await wait_for_signal(obj.sig, 2)\` (wait_frames is deprecated). \`double(Class)\` and \`stub(...)\` make test doubles. A test that cannot fail is not a test: when you fix a bug, show the new test failing on the old code first.

## 7. Not available here

Exports (no export templates), the editor, anything with a screen, audio or a display. Say so; do not improvise.

## 8. Leave the tree as the owner expects

New scripts with their .uid files, tests and scenes, and nothing else: nothing under \`.godot/\`, no logs, no copies. Don't pull an asset that is not licensed for this use; for each asset you add, record where it came from and its license next to it.
`;
