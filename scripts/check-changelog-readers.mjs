#!/usr/bin/env node
// npm run check:changelog-readers (#888): a script that checks a CHANGELOG entry reads it through
// scripts/lib/changelog-sections.mjs, which looks in Unreleased and every released section, so a release that moves
// an entry out of Unreleased keeps the check green.
// Scanned: every regular file under scripts/ (node_modules skipped) whose name ends .sh, .bash, .zsh, .mjs, .cjs,
// .js, .jsx, .ts, .mts, .cts, .tsx, .py, .ps1 or .psm1, or that has no extension and a first line starting "#!",
// except the helper and this check.
// Not scanned: files outside scripts/; data and other files (.json, .md, binaries and any other extension);
// extensionless files whose first line isn't a shebang; symbolic links (not followed).
// It fails, naming the file:
//   - on a line that names the Unreleased heading: "unreleased", in any case, with a "[" or "]" right before it or a
//     "]" right after it (spaces and a regex's backslash allowed between), so "[Unreleased", "\[Unreleased",
//     "[[]Unreleased" and "Unreleased]" are all caught;
//   - on a file that names CHANGELOG.md without naming the helper, unless NOT_READERS lists it with its reason;
//   - on a NOT_READERS entry whose file is gone, no longer names CHANGELOG.md, or now names the helper.
// Not caught: a script that spells the heading some other way (built from pieces, "\x5b", "## .Unreleased") and
// reaches CHANGELOG.md by a path that doesn't name it, or a script that imports the helper and also slices the text
// itself.
//   node scripts/check-changelog-readers.mjs             checks scripts/
//   node scripts/check-changelog-readers.mjs --selftest  also shows the check firing on seeded scripts and passing on
//                                                        seeded files it allows, and the helper's rows
// Prints one line per check; exit 1 when one fails. Ends with "changelog readers check passed." only at its end.
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { UNRELEASED_HEADING, changelogEntries, changelogSectionHolding, changelogSections } from "./lib/changelog-sections.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const HELPER = "scripts/lib/changelog-sections.mjs";
/** The helper (the one reader) and this check (its seeds name the heading) aren't scanned. */
const ALLOWED = new Set([HELPER, "scripts/check-changelog-readers.mjs"]);
const CODE = /\.(sh|bash|zsh|mjs|cjs|js|jsx|ts|mts|cts|tsx|py|ps1|psm1)$/;
const NAMES_UNRELEASED = /[[\]]\s*\\?\s*unreleased|unreleased\s*\\?\s*\]/i;
const NAMES_CHANGELOG = /changelog\.md/i;
const USES_HELPER = /lib\/changelog-sections\.mjs/;
/** Code files that name CHANGELOG.md without reading its entries: path, then the reason it isn't a reader. */
const NOT_READERS = new Map([
  ["scripts/smoke-model-control-tokens.sh", "CHANGELOG.md appears only in stub tool-call text; the file isn't read"],
]);

/** A code file: a listed extension, or no extension and a "#!" first line. */
const isCode = (full, name) => CODE.test(name) || (!name.includes(".") && readFileSync(full, "utf8").startsWith("#!"));

/** Every code file under <root>/scripts, as a path relative to root with "/" separators (node_modules skipped). */
function codeFiles(root) {
  const found = [];
  const walk = (dir) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.name === "node_modules") continue;
      const full = join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (entry.isFile() && isCode(full, entry.name)) found.push(relative(root, full).split(sep).join("/"));
    }
  };
  walk(join(root, "scripts"));
  return found.sort();
}

/** Each finding under <root>/scripts, outside ALLOWED: "file:line" for a line naming the heading, and a file naming
 * CHANGELOG.md without the helper. */
function offenders(root) {
  const out = [];
  for (const rel of codeFiles(root)) {
    if (ALLOWED.has(rel)) continue;
    const text = readFileSync(join(root, rel), "utf8");
    text.split("\n").forEach((line, i) => {
      if (NAMES_UNRELEASED.test(line)) out.push(`${rel}:${i + 1}`);
    });
    if (NAMES_CHANGELOG.test(text) && !USES_HELPER.test(text) && !NOT_READERS.has(rel)) out.push(`${rel}: names CHANGELOG.md but doesn't read it through ${HELPER}`);
  }
  return out;
}

/** Each NOT_READERS entry that is stale under <root>: the file is gone, or no longer names CHANGELOG.md, or now names
 * the helper. A stale entry would excuse whatever file later takes that path, so it fails the check. */
function staleNotReaders(root) {
  const out = [];
  for (const rel of NOT_READERS.keys()) {
    let text;
    try { text = readFileSync(join(root, rel), "utf8"); } catch { out.push(`${rel}: listed as a non-reader but missing`); continue; }
    if (!NAMES_CHANGELOG.test(text)) out.push(`${rel}: listed as a non-reader but no longer names CHANGELOG.md`);
    else if (USES_HELPER.test(text)) out.push(`${rel}: listed as a non-reader but now reads through the helper`);
  }
  return out;
}

const results = [];
const check = (name, ok, detail = "") => results.push({ name, ok, detail });

const found = offenders(ROOT);
check(`no script under scripts/ names the Unreleased heading, or names CHANGELOG.md without ${HELPER}`, found.length === 0, found.join(", "));
const stale = staleNotReaders(ROOT);
check(`each listed non-reader (${[...NOT_READERS.keys()].join(", ")}) still names CHANGELOG.md without the helper`, stale.length === 0, stale.join(", "));

if (process.argv.includes("--selftest")) {
  // Seeded trees: each holds one file under scripts/; the check must name it, or pass it.
  const helperText = readFileSync(join(ROOT, HELPER), "utf8");
  const seeds = [
    ["main's old WP8 slice (Unreleased up to the next heading)", "scripts/smoke-seeded.sh", 'const unreleased = changelog.slice(changelog.indexOf("## [Unreleased]"), changelog.indexOf("\\n## [", changelog.indexOf("## [Unreleased]") + 1));\n', true],
    ["a shell grep of the heading as a regex", "scripts/check-seeded.sh", "grep -A5 '^## \\[Unreleased\\]' CHANGELOG.md\n", true],
    ["a Python split on the heading", "scripts/tools/seeded.py", 'notes = open("CHANGELOG.md").read().split("## [Unreleased]")[1]\n', true],
    ["the heading in lower case", "scripts/seeded.mjs", 'const at = text.toLowerCase().indexOf("## [unreleased]");\n', true],
    ["a .mts script", "scripts/seeded.mts", 'const u = t.slice(t.indexOf("## [Unreleased]"));\n', true],
    ["an extensionless shell script with a shebang", "scripts/seeded-tool", "#!/usr/bin/env bash\nsed -n '/^## \\[Unreleased\\]/,/^## \\[[0-9]/p' CHANGELOG.md\n", true],
    ["a PowerShell script", "scripts/seeded.ps1", '$u = (Get-Content CHANGELOG.md -Raw) -split "## \\[Unreleased\\]"\n', true],
    ["a first-heading slice that doesn't name Unreleased", "scripts/seeded-first.mjs", 'const t = readFileSync("CHANGELOG.md", "utf8"); const a = t.indexOf("\\n## ["); const top = t.slice(a, t.indexOf("\\n## [", a + 1));\n', true],
    ["a regex class for the bracket", "scripts/seeded-class.mjs", "const at = text.search(/## [[]Unreleased/);\n", true],
    ["the heading without its opening bracket", "scripts/seeded-bracketless.sh", 'grep -n "Unreleased]" "$1"\n', true],
    ["a non-reader's text at another path", "scripts/smoke-seeded-tokens.sh", 'echo "CHANGELOG.md: a stub tool result"\n', true],
    ["the helper's own text at another path", "scripts/lib/changelog-copy.mjs", helperText, true],
    ["a script that names CHANGELOG.md and reads it through the helper", "scripts/seeded-ok.mjs", 'import { changelogSectionHolding } from "./lib/changelog-sections.mjs";\nconsole.log(changelogSectionHolding(readFileSync("CHANGELOG.md", "utf8"), "(#1)"));\n', false],
    ["a listed non-reader at its own path", "scripts/smoke-model-control-tokens.sh", 'echo "CHANGELOG.md: a stub tool result"\n', false],
    ["a data file holding the heading's text", "scripts/probe-sets/seeded.json", '{ "text": "## [Unreleased] in CHANGELOG.md" }\n', false],
    ["an extensionless file with no shebang", "scripts/seeded-notes", "## [Unreleased] in CHANGELOG.md\n", false],
    ["the helper's own text at the helper's path", HELPER, helperText, false],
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
    // A stale allowlist entry fails: its file missing, or no longer naming CHANGELOG.md; a current one passes.
    const [listed] = NOT_READERS.keys();
    const staleSeeds = [
      ["a listed non-reader that no longer exists", null, true],
      ["a listed non-reader that no longer names CHANGELOG.md", 'echo "a stub tool result"\n', true],
      ["a listed non-reader that still names CHANGELOG.md", 'echo "CHANGELOG.md: a stub tool result"\n', false],
    ];
    staleSeeds.forEach(([what, text, fails], i) => {
      const root = join(scratch, `s${i}`);
      mkdirSync(join(root, "scripts"), { recursive: true });
      if (text !== null) writeFileSync(join(root, listed), text);
      const hits = staleNotReaders(root);
      check(`selftest: ${what} ${fails ? "fails the check" : "passes"}`, fails ? hits.some((hit) => hit.startsWith(`${listed}:`)) : hits.length === 0, hits.join(", "));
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
  check("selftest: the helper doesn't count an intro that quotes the heading", changelogSectionHolding(`# Changelog\n\nEntries go under \`${U}\` first.\n\n${entry}\n\n${U}\n\n## [1.0.1] - 2026-12-30\n`, "(#1)") === undefined);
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
  console.log(`changelog readers check failed: ${failed} of ${results.length}. Read CHANGELOG entries through ${HELPER} (Unreleased and every released section).`);
  process.exit(1);
}
console.log(`changelog readers check passed (${results.length} checks).`);
