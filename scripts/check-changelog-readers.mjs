#!/usr/bin/env node
// npm run check:changelog-readers (#888): a script that checks a CHANGELOG entry reads it through
// scripts/lib/changelog-sections.mjs, which looks in Unreleased and every released section, so a release that moves
// an entry out of Unreleased keeps the check green. This check fails when any other code file under scripts/ (.sh,
// .bash, .mjs, .cjs, .js, .ts, .py) names the Unreleased heading itself: "[Unreleased" or a regex's "\[Unreleased", in
// any case. Data files (.json and the like) aren't scanned: they hold text, not readers. A script that spells the
// heading some other way (built from pieces, say) isn't caught.
//   node scripts/check-changelog-readers.mjs             checks scripts/
//   node scripts/check-changelog-readers.mjs --selftest  also shows the check firing on seeded scripts and passing on
//                                                        a seeded script that uses the helper, and the helper's rows
// Prints one line per check; exit 1 when one fails. Ends with "changelog readers check passed." only at its end.
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { UNRELEASED_HEADING, changelogEntries, changelogSectionHolding, changelogSections } from "./lib/changelog-sections.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
/** The helper (the one reader) and this check (its seeds name the heading) are the only files allowed to name it. */
const ALLOWED = new Set(["scripts/lib/changelog-sections.mjs", "scripts/check-changelog-readers.mjs"]);
const CODE = /\.(sh|bash|mjs|cjs|js|ts|py)$/;
const NAMES_UNRELEASED = /\\?\[\s*unreleased/i;

/** Every code file under <root>/scripts, as a path relative to root with "/" separators (node_modules skipped). */
function codeFiles(root) {
  const found = [];
  const walk = (dir) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.name === "node_modules") continue;
      const full = join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (entry.isFile() && CODE.test(entry.name)) found.push(relative(root, full).split(sep).join("/"));
    }
  };
  walk(join(root, "scripts"));
  return found.sort();
}

/** Each "file:line" under <root>/scripts, outside ALLOWED, whose line names the Unreleased heading. */
function offenders(root) {
  const out = [];
  for (const rel of codeFiles(root)) {
    if (ALLOWED.has(rel)) continue;
    readFileSync(join(root, rel), "utf8").split("\n").forEach((line, i) => {
      if (NAMES_UNRELEASED.test(line)) out.push(`${rel}:${i + 1}`);
    });
  }
  return out;
}

const results = [];
const check = (name, ok, detail = "") => results.push({ name, ok, detail });

const found = offenders(ROOT);
check("no script under scripts/ names the Unreleased heading outside scripts/lib/changelog-sections.mjs", found.length === 0, found.join(", "));

if (process.argv.includes("--selftest")) {
  // Seeded trees: each holds one script under scripts/; the check must name it, or pass it.
  const seeds = [
    ["main's old WP8 slice (Unreleased up to the next heading)", "scripts/smoke-seeded.sh", 'const unreleased = changelog.slice(changelog.indexOf("## [Unreleased]"), changelog.indexOf("\\n## [", changelog.indexOf("## [Unreleased]") + 1));\n', true],
    ["a shell grep of the heading as a regex", "scripts/check-seeded.sh", "grep -A5 '^## \\[Unreleased\\]' CHANGELOG.md\n", true],
    ["a Python split on the heading", "scripts/tools/seeded.py", 'notes = open("CHANGELOG.md").read().split("## [Unreleased]")[1]\n', true],
    ["the heading in lower case", "scripts/seeded.mjs", 'const at = text.toLowerCase().indexOf("## [unreleased]");\n', true],
    ["a script that reads through the helper", "scripts/seeded-ok.mjs", 'import { changelogSectionHolding } from "./lib/changelog-sections.mjs";\nconsole.log(changelogSectionHolding(text, "(#1)"));\n', false],
    ["a data file holding the heading's text", "scripts/probe-sets/seeded.json", '{ "text": "## [Unreleased]" }\n', false],
    ["the helper's own text at the helper's path", "scripts/lib/changelog-sections.mjs", readFileSync(join(ROOT, "scripts/lib/changelog-sections.mjs"), "utf8"), false],
    ["the helper's own text at another path", "scripts/lib/changelog-copy.mjs", readFileSync(join(ROOT, "scripts/lib/changelog-sections.mjs"), "utf8"), true],
  ];
  const scratch = mkdtempSync(join(tmpdir(), "check-changelog-readers."));
  try {
    seeds.forEach(([what, rel, text, fires], i) => {
      const root = join(scratch, `t${i}`);
      mkdirSync(dirname(join(root, rel)), { recursive: true });
      writeFileSync(join(root, rel), text);
      const hits = offenders(root);
      const named = hits.some((hit) => hit.startsWith(`${rel}:`));
      check(`selftest: ${what} ${fires ? "is named" : "passes"}`, fires ? named : hits.length === 0, hits.join(", "));
    });
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }

  // The helper: an entry under Unreleased or a release heading is found; none, or one only in the intro, isn't.
  const entry = "- **An entry (#1).** The text a check looks for.";
  const intro = "# Changelog\n\nEvery pull request adds its entry under **Unreleased**.\n\n";
  const U = UNRELEASED_HEADING;
  check("selftest: the helper finds an entry under Unreleased", changelogSectionHolding(`${intro}${U}\n\n### Added\n${entry}\n\n## [1.0.1] - 2026-12-30\n`, "(#1)") === U);
  check("selftest: the helper finds an entry under a release heading", changelogSectionHolding(`${intro}${U}\n\n## [1.0.1] - 2026-12-30\n\n### Added\n${entry}\n\n## [1.0.0] - 2026-12-29\n`, "(#1)") === "## [1.0.1] - 2026-12-30");
  check("selftest: the helper finds no entry in a CHANGELOG without it", changelogSectionHolding(`${intro}${U}\n\n## [1.0.1] - 2026-12-30\n\n### Added\n- another\n`, "(#1)") === undefined);
  check("selftest: the helper doesn't count the intro above Unreleased", changelogSectionHolding(`# Changelog\n\n${entry}\n\n${U}\n\n## [1.0.1] - 2026-12-30\n`, "(#1)") === undefined);
  // On the real CHANGELOG: sections start at Unreleased, and the entries are the file from Unreleased on.
  const changelog = readFileSync(join(ROOT, "CHANGELOG.md"), "utf8");
  const sections = changelogSections(changelog);
  check("selftest: the real CHANGELOG's first section is Unreleased and the next is a release", sections[0]?.startsWith(U) === true && /^## \[\d/.test(sections[1] ?? ""), `${sections.length} sections`);
  check("selftest: the real CHANGELOG's entries are the file from Unreleased to its end", changelogEntries(changelog) === changelog.slice(changelog.indexOf(U)));
}

let failed = 0;
for (const { name, ok, detail } of results) {
  console.log(`${ok ? "ok" : "FAIL"} ${name}${!ok && detail ? `: ${detail}` : ""}`);
  if (!ok) failed += 1;
}
if (failed) {
  console.log(`changelog readers check failed: ${failed} of ${results.length}. Read CHANGELOG entries through scripts/lib/changelog-sections.mjs (Unreleased and every released section).`);
  process.exit(1);
}
console.log("changelog readers check passed.");
