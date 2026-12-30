// Skill files (#403), the checks that need no gateway: F1 (the happy path, CLI and core, and the edge
// controls), F2 (every refusal), F3 (the sandbox's mirror) and F5 (skill_load's pointer and the cut).
// Run by scripts/smoke-skill-files.sh, which sets RUNTIME (an initialised runtime), SKILLS (its skills
// directory) and PROJECT_ROOT. Prints PASS or FAIL <name> for each check, so the mutation script can tell
// which check failed; exits 1 if any did. Synthetic content only.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  existsSync,
  linkSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";

const ROOT = process.env.PROJECT_ROOT;
const RUNTIME = process.env.RUNTIME;
const SKILLS = process.env.SKILLS;
const core = await import(join(ROOT, "packages/mindstone-core/dist/index.js"));
// F6 reads the packages' sources with the TypeScript parser (a dependency already).
const ts = (await import(join(ROOT, "node_modules/typescript/lib/typescript.js"))).default;
const WORK = mkdtempSync(join(RUNTIME, "work-"));

let failed = 0;
function check(name, ok, detail = "") {
  if (ok) console.log(`PASS ${name}`);
  else {
    failed += 1;
    console.log(`FAIL ${name}${detail ? `: ${String(detail).slice(0, 400)}` : ""}`);
  }
}
function attempt(name, fn) {
  try {
    fn();
  } catch (error) {
    check(name, false, `threw: ${error instanceof Error ? error.stack : String(error)}`);
  }
}
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const MiB = 1024 * 1024;
const L = core.SKILL_FILES_LIMITS;

/** A folder of files: { "a/b.md": "text" | Buffer }. */
function fixture(name, files) {
  const dir = join(WORK, name);
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  for (const [path, content] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), content);
  }
  return dir;
}
function cli(args, options = {}) {
  const r = spawnSync(join(ROOT, "scripts/mindstone"), args, { cwd: ROOT, env: { ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: RUNTIME, NO_COLOR: "1" }, encoding: "utf8", timeout: options.timeout ?? 60_000 });
  return { status: r.status, out: `${r.stdout ?? ""}${r.stderr ?? ""}`, timedOut: r.error?.code === "ETIMEDOUT" };
}
/** Every entry under `dir`, relative, with "/" appended to folders. */
function tree(dir) {
  const out = [];
  const walk = (d, rel) => {
    for (const name of readdirSync(d).sort()) {
      const full = join(d, name);
      const r = rel ? `${rel}/${name}` : name;
      const st = lstatSync(full);
      if (st.isDirectory()) {
        out.push(`${r}/`);
        walk(full, r);
      } else out.push(r);
    }
  };
  walk(dir, "");
  return out;
}
const entry = (path, content = "x") => ({ path, bytes: Buffer.isBuffer(content) ? content : Buffer.from(content) });
const upload = (path, content = "x") => ({ path, contentBase64: Buffer.from(content).toString("base64") });
const draftDir = (skills, id) => join(skills, "drafts", id);

// ---------------------------------------------------------------- F1: the happy path (CLI and core)
attempt("F1 build --from-dir drafts the files with a sorted manifest", () => {
  const src = fixture("cli-skill", {
    "SKILL.md": "# CLI skill\nRead references/checklist.md, then run scripts/hello.py.\n",
    "skill.json": JSON.stringify({ id: "cli-skill", label: "CLI skill", description: "From a folder", version: "2.0.0" }),
    "files/scripts/hello.py": "print('HELLO-MARK')\n",
    "files/references/checklist.md": "CHECKLIST-MARK\n",
  });
  const r = cli(["skill", "build", "--from-dir", src]);
  const json = JSON.parse(readFileSync(join(draftDir(SKILLS, "cli-skill"), "skill.json"), "utf8"));
  const want = [
    { path: "references/checklist.md", size: 15, sha256: sha("CHECKLIST-MARK\n") },
    { path: "scripts/hello.py", size: 20, sha256: sha("print('HELLO-MARK')\n") },
  ];
  check("F1 build --from-dir drafts the files with a sorted manifest", r.status === 0 && JSON.stringify(json.files) === JSON.stringify(want) && json.version === "2.0.0" && r.out.includes("2 files, 35 bytes: review them at"), `${r.status} ${r.out} ${JSON.stringify(json.files)}`);
  const listed = cli(["skill", "files", "cli-skill", "--draft"]);
  check("F1 skill files lists a draft's files", listed.status === 0 && listed.out.includes(sha("CHECKLIST-MARK\n")) && listed.out.includes("scripts/hello.py"), listed.out);
});
attempt("F1 install keeps the manifest and writes files/", () => {
  const before = JSON.parse(readFileSync(join(draftDir(SKILLS, "cli-skill"), "skill.json"), "utf8")).files;
  const r = cli(["skill", "install", "cli-skill"]);
  const installed = JSON.parse(readFileSync(join(SKILLS, "cli-skill", "skill.json"), "utf8"));
  const ok = r.status === 0
    && JSON.stringify(installed.files) === JSON.stringify(before)
    && readFileSync(join(SKILLS, "cli-skill", "files/references/checklist.md"), "utf8") === "CHECKLIST-MARK\n"
    && !existsSync(draftDir(SKILLS, "cli-skill"))
    && r.out.includes("(2 files, 35 bytes)");
  check("F1 install keeps the manifest and writes files/", ok, r.out);
  const fileMode = statSync(join(SKILLS, "cli-skill", "files/scripts/hello.py")).mode & 0o777;
  const dirMode = statSync(join(SKILLS, "cli-skill", "files/scripts")).mode & 0o777;
  const rootMode = statSync(join(SKILLS, "cli-skill", "files")).mode & 0o777;
  check("F1 files are 0644 and folders 0755", fileMode === 0o644 && dirMode === 0o755 && rootMode === 0o755, `file ${fileMode.toString(8)} dir ${dirMode.toString(8)} root ${rootMode.toString(8)}`);
  const list = JSON.parse(cli(["skill", "list", "--json"]).out);
  const row = list.skills.find((s) => s.id === "cli-skill" && s.source === "installed");
  check("F1 skill list shows fileCount and fileBytes", row?.fileCount === 2 && row?.fileBytes === 35, JSON.stringify(row));
});
attempt("F1 uninstall removes the skill folder", () => {
  const r = cli(["skill", "uninstall", "cli-skill"]);
  check("F1 uninstall removes the skill folder", r.status === 0 && !existsSync(join(SKILLS, "cli-skill")), r.out);
});
attempt("F1 a Claude-style folder imports", () => {
  const md = "---\nname: pdf-helper\ndescription: >\n  Helps with PDF forms.\n  Two lines, folded.\nlicense: Apache-2.0\nmetadata:\n  version: 9\n---\n\n# PDF helper\n\nRead references/forms.md. Run python3 scripts/fill.py.\n";
  const src = fixture("claude-style", { "SKILL.md": md, "references/forms.md": "FORMS-MARK\n", "scripts/fill.py": "print('FILL')\n", "LICENSE.txt": "Apache\n" });
  const r = cli(["skill", "build", "--from-dir", src]);
  const dir = draftDir(SKILLS, "pdf-helper");
  const json = existsSync(join(dir, "skill.json")) ? JSON.parse(readFileSync(join(dir, "skill.json"), "utf8")) : {};
  const ok = r.status === 0
    && json.id === "pdf-helper"
    && json.label === "PDF helper"
    && json.description === "Helps with PDF forms. Two lines, folded."
    && JSON.stringify((json.files ?? []).map((f) => f.path)) === JSON.stringify(["LICENSE.txt", "references/forms.md", "scripts/fill.py"])
    && readFileSync(join(dir, "SKILL.md"), "utf8") === md
    && readFileSync(join(dir, "files/references/forms.md"), "utf8") === "FORMS-MARK\n";
  check("F1 a Claude-style folder imports (front matter, its folders under files/, SKILL.md unchanged)", ok, `${r.out} ${JSON.stringify(json)}`);
  const header = core.parseSkillMarkdownFrontMatter('---\nname: "quoted-name"\ndescription: \'It\'\'s plain\' # not this\nallowed-tools:\n  - Read\n---\nbody');
  check("F1 a SKILL.md header: quoted values, a comment, a list skipped", header.name === "quoted-name" && header.description === "It's plain" && !("allowed-tools" in header), JSON.stringify(header));
  rmSync(dir, { recursive: true, force: true });
});
attempt("F1 edge controls accepted", () => {
  const many = Array.from({ length: 200 }, (_, i) => entry(`f${String(i).padStart(3, "0")}.txt`));
  check("F1 edge controls accepted: 200 files", core.checkSkillFileSet(many).ok);
  const manyDir = fixture("edge-200", Object.fromEntries(many.map((e) => [e.path, "x"])));
  check("F1 edge controls accepted: 200 files read from disk", core.readSkillFilesDir(manyDir).ok);
  check("F1 edge controls accepted: a 2 MiB file", core.checkSkillFileSet([entry("big.bin", Buffer.alloc(2 * MiB))]).ok);
  const full = [0, 1, 2, 3].map((i) => entry(`part${i}.bin`, Buffer.alloc(2 * MiB)));
  check("F1 edge controls accepted: exactly 8 MiB in all", core.checkSkillFileSet(full).ok);
  const deep = "a/b/c/d/e/f/g/h.md";
  check("F1 edge controls accepted: depth 8", core.checkSkillFileSet([entry(deep)]).ok);
  check("F1 edge controls accepted: depth 8 read from disk", core.readSkillFilesDir(fixture("edge-deep", { [deep]: "x" })).ok);
  check("F1 edge controls accepted: a 100-byte part", core.checkSkillFileSet([entry("p".repeat(100))]).ok);
  const long = `${"a".repeat(100)}/${"b".repeat(100)}/${"c".repeat(38)}`;
  check("F1 edge controls accepted: a 240-byte path", long.length === 240 && core.checkSkillFileSet([entry(long)]).ok);
});

// ---------------------------------------------------------------- F2: refusals
/** A CLI build of a folder that must be refused: non-zero, the reason named, no draft written. */
function refusedBuild(name, src, id, reason, options = {}) {
  const r = cli(["skill", "build", "--from-dir", src, "--id", id], options);
  const ok = !r.timedOut && r.status !== 0 && r.out.includes(reason) && !existsSync(draftDir(SKILLS, id));
  check(name, ok, `${r.timedOut ? "timed out; " : ""}status ${r.status}: ${r.out.trim().split("\n").slice(-2).join(" | ")}`);
  return r;
}
attempt("F2 source folder refusals", () => {
  const secret = join(WORK, "SENTINEL-SECRET.txt");
  writeFileSync(secret, "SENTINEL-SECRET-VALUE\n");
  const base = { "SKILL.md": "# Bad\n", "skill.json": JSON.stringify({ label: "Bad", description: "Bad" }) };
  let src = fixture("linked-file", { ...base, "files/ok.md": "ok" });
  symlinkSync(secret, join(src, "files/secret.md"));
  const r = refusedBuild("F2 a linked file is refused", src, "linked-file", '"secret.md" is a link');
  check("F2 a linked file's target is never copied", !r.out.includes("SENTINEL-SECRET-VALUE"));
  src = fixture("linked-folder", { ...base, "files/ok.md": "ok" });
  mkdirSync(join(WORK, "outside-folder"), { recursive: true });
  writeFileSync(join(WORK, "outside-folder/x.md"), "OUTSIDE");
  symlinkSync(join(WORK, "outside-folder"), join(src, "files/refs"));
  refusedBuild("F2 a linked folder is refused", src, "linked-folder", '"refs" is a link');
  src = fixture("linked-files-dir", { ...base });
  symlinkSync(join(WORK, "outside-folder"), join(src, "files"));
  refusedBuild("F2 a files folder that is a link is refused", src, "linked-files-dir", "the files folder is a link");
  src = fixture("hard-link", { ...base, "files/a.md": "HARD" });
  linkSync(join(src, "files/a.md"), join(WORK, "hard-link-other"));
  refusedBuild("F2 a hard-linked file is refused", src, "hard-link", '"a.md" has another hard link');
  src = fixture("fifo", { ...base, "files/ok.md": "ok" });
  const mk = spawnSync("mkfifo", [join(src, "files/pipe")]);
  if (mk.status !== 0) check("F2 a FIFO is refused", false, "control: mkfifo failed");
  else refusedBuild("F2 a FIFO is refused", src, "fifo", '"pipe" is not a regular file or a folder', { timeout: 10_000 });
  src = fixture("stray-top", { ...base, "files/ok.md": "ok", "references/x.md": "x" });
  refusedBuild("F2 a stray top-level folder beside files/ is refused", src, "stray-top", 'put "references" under files/');
  src = fixture("hidden", { ...base, "references/.hidden": "x" });
  refusedBuild("F2 a hidden file in a Claude-style folder is refused", src, "hidden", "has a part that isn't allowed");
  src = fixture("lying-manifest", { "SKILL.md": "# Lie\n", "skill.json": JSON.stringify({ label: "Lie", description: "Lie", files: [{ path: "a.md", size: 1, sha256: sha("y") }] }), "files/a.md": "x" });
  refusedBuild("F2 a source skill.json whose files list doesn't match is refused", src, "lying-manifest", "changed after it was checked");
});
attempt("F2 path strings refused", () => {
  const refused = (path) => !core.decodeSkillFilesUpload([upload(path)]).ok && core.validateSkillFilePath(path) !== undefined;
  check("F2 ../ escape refused", refused("../x"));
  for (const bad of ["/etc/passwd", "a/../../x", "a//b", "a/./b", "", "a\\b", "a\u0000b", ".hidden", "-rf", "a b", "é.md", "a.", "a/", "./a", "a/.."]) {
    check(`F2 path refused: ${JSON.stringify(bad)}`, refused(bad));
  }
  check("F2 files/SKILL.md refused", refused("SKILL.md") && refused("Skill.MD") && refused("skill.json"));
  check("F2 a SKILL.md below the top is fine", core.checkSkillFileSet([entry("docs/SKILL.md")]).ok);
  check("F2 A.md and a.md refused", !core.decodeSkillFilesUpload([upload("A.md"), upload("a.md")]).ok);
  check("F2 the same path twice refused", !core.checkSkillFileSet([entry("a.md"), entry("a.md")]).ok);
  check("F2 a and a/b refused", !core.decodeSkillFilesUpload([upload("a"), upload("a/b")]).ok && !core.checkSkillFileSet([entry("A"), entry("a/b")]).ok);
});
attempt("F2 limits", () => {
  check("F2 201 files refused", !core.checkSkillFileSet(Array.from({ length: 201 }, (_, i) => entry(`f${i}`))).ok);
  check("F2 201 files read from disk refused", !core.readSkillFilesDir(fixture("limit-201", Object.fromEntries(Array.from({ length: 201 }, (_, i) => [`f${i}`, "x"])))).ok);
  check("F2 a 2 MiB + 1 file refused", !core.checkSkillFileSet([entry("big.bin", Buffer.alloc(2 * MiB + 1))]).ok);
  check("F2 a 2 MiB + 1 file read from disk refused", !core.readSkillFilesDir(fixture("limit-big", { "big.bin": Buffer.alloc(2 * MiB + 1) })).ok);
  check("F2 8 MiB + 1 total refused", !core.checkSkillFileSet([0, 1, 2, 3].map((i) => entry(`p${i}`, Buffer.alloc(2 * MiB))).concat([entry("one", "1")])).ok);
  check("F2 depth 9 refused", !core.checkSkillFileSet([entry("a/b/c/d/e/f/g/h/i.md")]).ok);
  check("F2 depth 9 read from disk refused", !core.readSkillFilesDir(fixture("limit-deep", { "a/b/c/d/e/f/g/h/i.md": "x" })).ok);
  check("F2 a 101-byte part refused", !core.checkSkillFileSet([entry("p".repeat(101))]).ok);
  check("F2 a 241-byte path refused", !core.checkSkillFileSet([entry(`${"a".repeat(100)}/${"b".repeat(100)}/${"c".repeat(39)}`)]).ok);
  check("F2 non-canonical base64 refused", !core.decodeSkillFilesUpload([{ path: "a.md", contentBase64: "eA" }]).ok && !core.decodeSkillFilesUpload([{ path: "a.md", contentBase64: "eB==" }]).ok && !core.decodeSkillFilesUpload([{ path: "a.md", contentBase64: "e A=" }]).ok);
  check("F2 an upload's mismatched sha256 refused", !core.decodeSkillFilesUpload([{ ...upload("a.md", "x"), sha256: sha("y") }]).ok && core.decodeSkillFilesUpload([{ ...upload("a.md", "x"), sha256: sha("x") }]).ok);
  check("F2 an upload's unknown key refused", !core.decodeSkillFilesUpload([{ ...upload("a.md"), mode: 0o755 }]).ok);
});
attempt("F2 after build", () => {
  const skills = join(WORK, "after-build-skills");
  const v1 = core.buildMindStoneSkillDraft({ skillsDir: skills, id: "after-build", label: "After", description: "After", skillMarkdown: "# V1", files: [entry("a.md", "AAAA"), entry("b.md", "BBBB")] });
  const i1 = core.installMindStoneSkill(skills, "after-build");
  if (!v1.ok || !i1.ok) { check("F2 a draft changed after build is refused", false, `control: ${JSON.stringify(v1)} ${JSON.stringify(i1)}`); return; }
  const installedJson = readFileSync(join(skills, "after-build/skill.json"), "utf8");
  const redraft = () => core.buildMindStoneSkillDraft({ skillsDir: skills, id: "after-build", label: "After", description: "After", skillMarkdown: "# V2", files: [entry("a.md", "A2A2"), entry("b.md", "B2B2")], force: true });
  const untouched = () => readFileSync(join(skills, "after-build/skill.json"), "utf8") === installedJson && readFileSync(join(skills, "after-build/files/a.md"), "utf8") === "AAAA";
  redraft();
  writeFileSync(join(draftDir(skills, "after-build"), "files/a.md"), "AXAX");
  let r = core.installMindStoneSkill(skills, "after-build", { force: true });
  check("F2 a draft changed after build is refused", !r.ok && r.code === "invalid_files" && /changed after it was checked/.test(r.error) && untouched(), JSON.stringify(r));
  redraft();
  writeFileSync(join(draftDir(skills, "after-build"), "files/extra.md"), "EXTRA");
  r = core.installMindStoneSkill(skills, "after-build", { force: true });
  check("F2 a file added to the draft is refused", !r.ok && r.code === "invalid_files" && /not in the skill's manifest/.test(r.error) && untouched(), JSON.stringify(r));
  redraft();
  rmSync(join(draftDir(skills, "after-build"), "files/b.md"));
  r = core.installMindStoneSkill(skills, "after-build", { force: true });
  check("F2 a file removed from the draft is refused", !r.ok && r.code === "invalid_files" && /is missing/.test(r.error) && untouched(), JSON.stringify(r));
  redraft();
  rmSync(join(draftDir(skills, "after-build"), "files/b.md"));
  symlinkSync(join(skills, "after-build/files/b.md"), join(draftDir(skills, "after-build"), "files/b.md"));
  r = core.installMindStoneSkill(skills, "after-build", { force: true });
  check("F2 a draft file swapped for a link is refused", !r.ok && r.code === "invalid_files" && /is a link/.test(r.error) && untouched(), JSON.stringify(r));
  // A text-only draft (manifest absent) with files in its folder: those were never recorded.
  core.buildMindStoneSkillDraft({ skillsDir: skills, id: "after-build", label: "After", description: "After", skillMarkdown: "# V3", files: [], force: true });
  mkdirSync(join(draftDir(skills, "after-build"), "files"), { recursive: true });
  writeFileSync(join(draftDir(skills, "after-build"), "files/sneaky.md"), "SNEAKY");
  r = core.installMindStoneSkill(skills, "after-build", { force: true });
  check("F2 unrecorded files in a text-only draft are refused", !r.ok && r.code === "invalid_files" && untouched(), JSON.stringify(r));
  // The real thing still installs, and replaces the files.
  redraft();
  r = core.installMindStoneSkill(skills, "after-build", { force: true });
  check("F2 control: an unchanged draft installs over it", r.ok && readFileSync(join(skills, "after-build/files/a.md"), "utf8") === "A2A2", JSON.stringify(r));
  // Without files, a skill that has them is never replaced: a chat proposal's or a default's write is refused.
  const before = readFileSync(join(skills, "after-build/skill.json"), "utf8");
  let threw;
  try {
    core.writeInstalledMindStoneSkill(skills, { id: "after-build", label: "Text", description: "Text" }, "# text only");
  } catch (error) {
    threw = error;
  }
  check("F2 writer refuses to drop a skill's files", threw?.code === "skill_has_files" && readFileSync(join(skills, "after-build/skill.json"), "utf8") === before && existsSync(join(skills, "after-build/files/a.md")), String(threw));
  // A re-draft from scratch without files carries them forward; files: [] removes them.
  const carried = core.buildMindStoneSkillDraft({ skillsDir: skills, id: "after-build", label: "Edited", description: "Edited", force: true });
  check("F2 a from-scratch re-draft carries the files forward", carried.ok && carried.artifact.files?.length === 2 && readFileSync(join(draftDir(skills, "after-build"), "files/a.md"), "utf8") === "A2A2", JSON.stringify(carried));
  writeFileSync(join(skills, "after-build/files/a.md"), "TAMP");
  const tampered = core.buildMindStoneSkillDraft({ skillsDir: skills, id: "after-build", label: "Edited", description: "Edited", force: true });
  check("F2 carrying forward files that don't match the manifest is refused", !tampered.ok && tampered.code === "invalid_files", JSON.stringify(tampered));
  writeFileSync(join(skills, "after-build/files/a.md"), "A2A2");
  const none = core.buildMindStoneSkillDraft({ skillsDir: skills, id: "after-build", label: "Edited", description: "Edited", files: [], force: true });
  check("F2 files: [] drafts none", none.ok && !none.artifact.files && !existsSync(join(draftDir(skills, "after-build"), "files")), JSON.stringify(none));
});
attempt("F2 swaps during the read", () => {
  const sentinel = join(WORK, "swap-sentinel.txt");
  writeFileSync(sentinel, "SWAP-SENTINEL");
  let dir = fixture("swap-regular", { "a.md": "AAAA", "b.md": "BBBB" });
  let r = core.readSkillFilesDir(dir, { hooks: { afterWalk: (walked) => {
    const target = walked.find((w) => w.path === "a.md").full;
    writeFileSync(`${target}.new`, "AAAA");
    renameSync(`${target}.new`, target);
  } } });
  check("F2 a file swapped after the walk is refused", !r.ok && /changed while it was read/.test(r.error), JSON.stringify(r).slice(0, 300));
  dir = fixture("swap-link", { "a.md": "AAAA", "b.md": "BBBB" });
  r = core.readSkillFilesDir(dir, { hooks: { afterWalk: (walked) => {
    const target = walked.find((w) => w.path === "a.md").full;
    unlinkSync(target);
    symlinkSync(sentinel, target);
  } } });
  check("F2 a file swapped for a link after the walk is refused", !r.ok && /became a link/.test(r.error), JSON.stringify(r).slice(0, 300));
  dir = fixture("swap-control", { "a.md": "AAAA" });
  check("F2 control: an unswapped folder reads", core.readSkillFilesDir(dir, { hooks: { afterWalk: () => undefined } }).ok);
});
attempt("F2 writer refuses an unchecked path", () => {
  const parent = join(WORK, "writer");
  mkdirSync(parent, { recursive: true });
  const throwsFor = (path) => {
    try {
      core.writeSkillFilesTree(parent, [entry(path)]);
      return false;
    } catch (error) {
      return error?.code === "invalid_files";
    }
  };
  check("F2 writer refuses an unchecked path", throwsFor("SKILL.md") && throwsFor(".hidden") && throwsFor("a//b") && !existsSync(join(parent, "files")), tree(parent).join(","));
  check("F2 writer refuses ../", throwsFor("../escape") && !existsSync(join(WORK, "escape")));
  const leftovers = readdirSync(parent).filter((name) => name.startsWith(".files-"));
  check("F2 a refused write leaves no staging folder", leftovers.length === 0, leftovers.join(","));
});
attempt("F2 a malformed manifest fails the load", () => {
  const skills = join(WORK, "malformed-skills");
  const good = { path: "a.md", size: 1, sha256: sha("x") };
  const variants = {
    escape: [{ ...good, path: "../a.md" }],
    "extra key": [{ ...good, mode: 755 }],
    "bad sha": [{ ...good, sha256: "0".repeat(63) }],
    unsorted: [{ ...good, path: "b.md" }, good],
    "too big": [{ ...good, size: 2 * MiB + 1 }],
    "not a list": { a: 1 },
    reserved: [{ ...good, path: "SKILL.md" }],
    "case clash": [{ ...good, path: "A.md" }, good],
  };
  const results = [];
  for (const [name, files] of Object.entries(variants)) {
    const id = `bad-${name.replace(/ /g, "-")}`;
    mkdirSync(join(skills, id, "files"), { recursive: true });
    writeFileSync(join(skills, id, "skill.json"), JSON.stringify({ id, label: id, description: id, files }));
    writeFileSync(join(skills, id, "SKILL.md"), "# x\n");
    writeFileSync(join(skills, id, "files/a.md"), "x");
    const loaded = core.loadMindStoneSkillArtifact(skills, id, "installed");
    results.push(`${name}:${loaded.ok ? "LOADED" : "refused"}`);
  }
  check("F2 a malformed manifest fails the load", results.every((r) => r.endsWith("refused")), results.join(" "));
  mkdirSync(join(skills, "good-one", "files"), { recursive: true });
  writeFileSync(join(skills, "good-one", "skill.json"), JSON.stringify({ id: "good-one", label: "g", description: "g", files: [good] }));
  writeFileSync(join(skills, "good-one", "SKILL.md"), "# x\n");
  const ok = core.loadMindStoneSkillArtifact(skills, "good-one", "installed");
  check("F2 control: a well-formed manifest loads", ok.ok && ok.skill.artifact.files?.length === 1, JSON.stringify(ok));
});
{
  // Packs (#403 keeps "install refuses" true on every way in): skill files in a pack are refused.
  const packRuntime = join(WORK, "pack-runtime");
  const paths = core.runtimePathsFromEnv({ MINDSTONE_AGENT_RUNTIME_DIR: packRuntime });
  mkdirSync(paths.dataDir, { recursive: true });
  const config = { packs: { allowUnsigned: true } };
  const makePack = (name, extra) => {
    const src = fixture(`pack-${name}`, {
      "skills/pack-skill/skill.json": JSON.stringify({ id: "pack-skill", label: "Pack skill", description: "From a pack" }),
      "skills/pack-skill/SKILL.md": "# Pack skill\n",
      ...extra,
      "pack.json": JSON.stringify({
        schemaVersion: 1, id: `smoke/${name}`, class: "content", name, description: "Skill files smoke", version: "0.1.0", tier: "free",
        engines: { mindstone: ">=0.0.0" }, artifacts: { skills: ["pack-skill"] },
        safety: { reviewStatus: "reviewed", reviewedBy: "smoke", reviewedAt: "2026-12-01T00:00:00Z", promptSurfacesRule: 1, promptSurfaces: [] },
        files: "MANIFEST.sha256",
      }),
    });
    mkdirSync(join(WORK, `pack-out-${name}`), { recursive: true });
    const built = core.buildPack(src, { outDir: join(WORK, `pack-out-${name}`), deriveSurfaces: true });
    if (!built.ok) throw new Error(`control: the pack didn't build: ${built.errors.join("; ")}`);
    return built.archivePath;
  };
  try {
    const withFiles = await core.installPackArchive(makePack("withfiles", { "skills/pack-skill/files/x.md": "X" }), { config, paths, unsigned: true, acceptUnreviewed: true });
    check("F2 a pack with skill files is refused", !withFiles.ok && withFiles.errors.join(" ").includes("skill files aren't supported in packs yet"), JSON.stringify(withFiles).slice(0, 300));
    const listed = await core.installPackArchive(makePack("listed", { "skills/pack-skill/skill.json": JSON.stringify({ id: "pack-skill", label: "Pack skill", description: "From a pack", files: [] }) }), { config, paths, unsigned: true, acceptUnreviewed: true });
    check("F2 a pack whose skill.json lists files is refused", !listed.ok && listed.errors.join(" ").includes("has a files list"), JSON.stringify(listed).slice(0, 300));
    const plain = await core.installPackArchive(makePack("plain", {}), { config, paths, unsigned: true, acceptUnreviewed: true });
    check("F2 control: the same pack without files installs", plain.ok, JSON.stringify(plain).slice(0, 300));
    // An installed skill with files under the pack's skill id (a fresh runtime): the pack can't replace it, even with force.
    const paths2 = core.runtimePathsFromEnv({ MINDSTONE_AGENT_RUNTIME_DIR: join(WORK, "pack-runtime-2") });
    const other = join(paths2.dataDir, "skills");
    core.writeInstalledMindStoneSkill(other, { id: "pack-skill", label: "Mine", description: "Mine" }, "# mine", { files: [entry("keep.md", "KEEP")] });
    const over = await core.installPackArchive(makePack("over", {}), { config, paths: paths2, unsigned: true, acceptUnreviewed: true, force: true });
    check("F2 a pack over an installed skill with files is refused", !over.ok && over.errors.join(" ").includes("installed with files") && readFileSync(join(other, "pack-skill/files/keep.md"), "utf8") === "KEEP", JSON.stringify(over).slice(0, 300));
  } catch (error) {
    check("F2 a pack with skill files is refused", false, `threw: ${error instanceof Error ? error.message : String(error)}`);
  }
}

// ---------------------------------------------------------------- F2: links, folders, FIFOs and failures, by behaviour
attempt("F2 behaviour", () => {
  const outside = join(WORK, "outside-tree");
  mkdirSync(outside, { recursive: true });
  writeFileSync(join(outside, "x.md"), "OUTSIDE-MARK");
  writeFileSync(join(outside, "SKILL.md"), "# OUTSIDE-SKILL-MARK\n");
  // A folder replaced by a link after it was opened, before it is listed: never read through.
  const swapDir = fixture("swap-folder", { "refs/x.md": "INSIDE-MARK", "top.md": "TOP" });
  let r = core.readSkillFilesDir(swapDir, { hooks: { afterOpenDir: (folder) => {
    if (folder.path !== "refs") return;
    renameSync(folder.full, `${folder.full}.moved`);
    symlinkSync(outside, folder.full);
  } } });
  const leaked = r.ok && r.entries.some((e) => e.bytes.toString().includes("OUTSIDE-MARK"));
  check("F2 a folder swapped for a link during the walk is not followed", !r.ok && !leaked && /changed while it was read/.test(r.error), JSON.stringify(r).slice(0, 300));
  // The same through the CLI's --from-dir (no manifest to compare against).
  const src = fixture("swap-folder-src", { "SKILL.md": "# Swap\n", "skill.json": JSON.stringify({ label: "Swap", description: "Swap" }), "refs/x.md": "INSIDE-MARK" });
  const viaSource = core.readSkillSourceDir(src, { overrides: { id: "swap-src" }, hooks: { afterOpenDir: (folder) => {
    if (folder.path !== "refs") return;
    renameSync(folder.full, `${folder.full}.moved`);
    symlinkSync(outside, folder.full);
  } } });
  check("F2 --from-dir: a folder swapped for a link during the walk is not followed", !viaSource.ok && !JSON.stringify(viaSource).includes("OUTSIDE-MARK"), JSON.stringify(viaSource).slice(0, 300));
  // SKILL.md that is a link: refused, its target never read.
  const linkMd = fixture("link-skillmd", { "skill.json": JSON.stringify({ label: "Link", description: "Link" }), "files/a.md": "A" });
  symlinkSync(join(outside, "SKILL.md"), join(linkMd, "SKILL.md"));
  const lr = cli(["skill", "build", "--from-dir", linkMd, "--id", "link-skillmd"]);
  check("F2 a SKILL.md that is a link is refused", lr.status !== 0 && !existsSync(draftDir(SKILLS, "link-skillmd")) && lr.out.includes("SKILL.md is a link") && !lr.out.includes("OUTSIDE-SKILL-MARK"), lr.out.trim().split("\n").slice(-1)[0]);
  const direct = core.readRegularFileNoFollow(join(linkMd, "SKILL.md"), 1024, "SKILL.md");
  check("F2 the no-follow reader returns nothing for a link", !direct.ok && !JSON.stringify(direct).includes("OUTSIDE-SKILL-MARK"), JSON.stringify(direct));
  // A files folder that is a link: refused, and nothing of its target is copied.
  const linkFiles = fixture("link-files-behaviour", { "SKILL.md": "# L\n", "skill.json": JSON.stringify({ label: "L", description: "L" }) });
  symlinkSync(outside, join(linkFiles, "files"));
  const lf = core.readSkillSourceDir(linkFiles, { overrides: { id: "link-files-behaviour" } });
  check("F2 a files folder that is a link is never read", !lf.ok && !JSON.stringify(lf).includes("OUTSIDE-MARK"), JSON.stringify(lf).slice(0, 200));
  // 256 folders at most (the files folder counts as one).
  const flat = (n) => {
    const dir = join(WORK, `folders-${n}`);
    rmSync(dir, { recursive: true, force: true });
    for (let i = 0; i < n; i += 1) mkdirSync(join(dir, `d${i}`), { recursive: true });
    return dir;
  };
  check("F1 edge controls accepted: 256 folders", core.readSkillFilesDir(flat(255)).ok);
  const tooMany = core.readSkillFilesDir(flat(256));
  check("F2 more than 256 folders refused", !tooMany.ok && /at most 256 folders/.test(tooMany.error), JSON.stringify(tooMany).slice(0, 200));
  // A FIFO swapped in after the walk must not hang the read (run apart, with a deadline).
  const fifoDir = fixture("fifo-swap", { "a.md": "A" });
  const probe = spawnSync(process.execPath, ["--input-type=module", "-e", `
    import { spawnSync } from "node:child_process";
    import { rmSync } from "node:fs";
    const core = await import(${JSON.stringify(join(ROOT, "packages/mindstone-core/dist/index.js"))});
    const r = core.readSkillFilesDir(${JSON.stringify(fifoDir)}, { hooks: { afterWalk: (walked) => { rmSync(walked[0].full); spawnSync("mkfifo", [walked[0].full]); } } });
    console.log(JSON.stringify({ ok: r.ok, error: r.error }));
  `], { encoding: "utf8", timeout: 10_000 });
  const fifoOut = (probe.stdout ?? "").trim();
  check("F2 a FIFO swapped in after the walk doesn't hang the read", probe.error?.code !== "ETIMEDOUT" && probe.status === 0 && /"ok":false/.test(fifoOut), probe.error?.code === "ETIMEDOUT" ? "the read hung (killed after 10 s)" : `${probe.status} ${fifoOut} ${probe.stderr}`);
  // The pack check matches a files folder in any case.
  check("F2 a pack's FILES/ folder in any case is refused", Boolean(core.packSkillFileProblem("skills/pack-skill/FILES/x.md", Buffer.from("x"))) && Boolean(core.packSkillFileProblem("skills/pack-skill/Files", Buffer.from(""))) && !core.packSkillFileProblem("skills/pack-skill/SKILL.md", Buffer.from("# x")));
  // The total is checked while reading: refused before checkSkillFileSet sees the set.
  const big = fixture("total-while-reading", Object.fromEntries([0, 1, 2, 3, 4].map((i) => [`p${i}.bin`, Buffer.alloc(2 * MiB)])));
  const tr = core.readSkillFilesDir(big);
  check("F2 the total is checked while reading", !tr.ok && /hold at most \d+ bytes in all$/.test(tr.error), JSON.stringify(tr).slice(0, 200));
  // An install that fails part-way leaves the installed skill as it was, files and all.
  const iskills = join(WORK, "atomic-skills");
  core.writeInstalledMindStoneSkill(iskills, { id: "atomic", label: "Atomic", description: "Atomic" }, "# V1", { files: [entry("a.md", "OLD-A")] });
  const before = readFileSync(join(iskills, "atomic/skill.json"), "utf8");
  let threw = false;
  try {
    core.writeInstalledMindStoneSkill(iskills, { id: "atomic", label: "Atomic", description: "Atomic" }, "# V2", { files: [entry("b.md", "NEW-B")], hooks: { beforeSwap: () => { throw new Error("injected failure"); } } });
  } catch (error) {
    threw = /injected failure/.test(String(error?.message));
  }
  const intact = existsSync(join(iskills, "atomic/files/a.md")) && readFileSync(join(iskills, "atomic/files/a.md"), "utf8") === "OLD-A" && !existsSync(join(iskills, "atomic/files/b.md")) && readFileSync(join(iskills, "atomic/skill.json"), "utf8") === before && readFileSync(join(iskills, "atomic/SKILL.md"), "utf8").startsWith("# V1");
  const leftovers = readdirSync(iskills).filter((n) => n.startsWith("."));
  check("F2 a failure part-way through an install leaves the installed skill as it was", threw && intact && leftovers.length === 0, `the injected failure was raised: ${threw}; installed skill intact: ${intact}; leftovers: ${leftovers.join(",") || "none"}`);
  core.writeInstalledMindStoneSkill(iskills, { id: "atomic", label: "Atomic", description: "Atomic" }, "# V3", { files: [entry("b.md", "NEW-B")] });
  check("F2 control: the same install without the failure replaces it", readFileSync(join(iskills, "atomic/files/b.md"), "utf8") === "NEW-B" && !existsSync(join(iskills, "atomic/files/a.md")) && readdirSync(iskills).filter((n) => n.startsWith(".")).length === 0);
  // --from-dir gets the admin API's text checks.
  const textBase = { "files/a.md": "A" };
  const rtl = fixture("text-rtl", { ...textBase, "SKILL.md": "# ok\n", "skill.json": JSON.stringify({ label: "Safe‮evil", description: "d" }) });
  const zw = fixture("text-zw", { ...textBase, "SKILL.md": "# ok\nhidden​word\n", "skill.json": JSON.stringify({ label: "L", description: "d" }) });
  const nl = fixture("text-nl", { ...textBase, "SKILL.md": "# ok\n", "skill.json": JSON.stringify({ label: "L", description: "d" }) });
  const ver = fixture("text-version", { ...textBase, "SKILL.md": "# ok\n", "skill.json": JSON.stringify({ label: "L", description: "d", version: `1.0.0\u202e\u001b[2J${"x".repeat(5000)}` }) });
  const a = cli(["skill", "build", "--from-dir", rtl, "--id", "text-rtl"]);
  const b = cli(["skill", "build", "--from-dir", zw, "--id", "text-zw"]);
  const c = cli(["skill", "build", "--from-dir", nl, "--id", "text-nl", "--description", "two\nlines"]);
  const v = cli(["skill", "build", "--from-dir", ver, "--id", "text-version"]);
  const fine = cli(["skill", "build", "--from-dir", nl, "--id", "text-ok"]);
  check("F2 --from-dir refuses hidden, direction and control characters", a.status !== 0 && /label isn't allowed/.test(a.out) && b.status !== 0 && /SKILL\.md isn't allowed/.test(b.out) && c.status !== 0 && /description isn't allowed/.test(c.out) && v.status !== 0 && /version isn't allowed/.test(v.out) && !existsSync(draftDir(SKILLS, "text-version")) && !existsSync(draftDir(SKILLS, "text-rtl")) && !existsSync(draftDir(SKILLS, "text-zw")) && !existsSync(draftDir(SKILLS, "text-nl")), [a.out, b.out, c.out, v.out].map((o) => o.trim().split("\n").slice(-1)[0]).join(" / "));
  check("F2 control: the same folder with clean text builds", fine.status === 0 && existsSync(draftDir(SKILLS, "text-ok")), fine.out);
  // Where entries are named through the open folder (Linux), the folders' modes don't matter; elsewhere
  // (macOS) a folder another user can change is refused before it is read.
  const fdRelative = (() => { try { return lstatSync("/proc/self/fd").isDirectory(); } catch { return false; } })();
  const outsideMark = (r) => JSON.stringify(r).includes("OUTSIDE-MARK");
  const shared = fixture("shared-folder", { "refs/x.md": "INSIDE-MARK", "top.md": "TOP" });
  chmodSync(join(shared, "refs"), 0o777);
  const sr = core.readSkillFilesDir(shared, { hooks: {
    afterOpenDir: (folder) => { if (folder.path === "refs") { renameSync(folder.full, `${folder.full}.held`); symlinkSync(outside, folder.full); } },
    beforeFolderCheck: () => { const refs = join(shared, "refs"); if (lstatSync(refs).isSymbolicLink()) { unlinkSync(refs); renameSync(`${refs}.held`, refs); } },
  } });
  check("F2 without fd-relative names, a folder another user can change is refused",
    !outsideMark(sr) && (fdRelative ? sr.ok : !sr.ok && /can be changed by another user/.test(sr.error)), JSON.stringify(sr).slice(0, 300));
  chmodSync(join(shared, "refs"), 0o755);
  const sharedRoot = fixture("shared-root", { "a.md": "A" });
  chmodSync(sharedRoot, 0o777);
  const rr = core.readSkillFilesDir(sharedRoot);
  check("F2 without fd-relative names, a files folder another user can change is refused", fdRelative ? rr.ok : !rr.ok && /can be changed by another user/.test(rr.error), JSON.stringify(rr).slice(0, 200));
  chmodSync(sharedRoot, 0o755);
  const sharedParent = join(WORK, "shared-parent");
  mkdirSync(join(sharedParent, "inner/files"), { recursive: true });
  writeFileSync(join(sharedParent, "inner/files/a.md"), "A");
  chmodSync(sharedParent, 0o777);
  const pr = core.readSkillFilesDir(join(sharedParent, "inner/files"));
  check("F2 without fd-relative names, a folder above the files folder that another user can change is refused", fdRelative ? pr.ok : !pr.ok && /a folder above the files folder can be changed by another user/.test(pr.error), JSON.stringify(pr).slice(0, 200));
  // The same folder reached through a link is judged where it really is.
  const viaLink = join(WORK, "shared-parent-link");
  symlinkSync(sharedParent, viaLink);
  const lr2 = core.readSkillFilesDir(join(viaLink, "inner/files"));
  check("F2 without fd-relative names, a folder above reached through a link is judged by its real path", fdRelative ? lr2.ok : !lr2.ok && /a folder above the files folder can be changed by another user/.test(lr2.error), JSON.stringify(lr2).slice(0, 200));
  chmodSync(sharedParent, 0o1777);
  const stickyParent = core.readSkillFilesDir(join(sharedParent, "inner/files"));
  check("F2 control: a sticky folder above (as /tmp is) is allowed", stickyParent.ok, JSON.stringify(stickyParent).slice(0, 200));
  chmodSync(sharedParent, 0o755);
  const sharedSource = fixture("shared-source", { "SKILL.md": "# S\n", "skill.json": JSON.stringify({ label: "S", description: "S" }), "files/a.md": "A" });
  chmodSync(sharedSource, 0o777);
  const ss = cli(["skill", "build", "--from-dir", sharedSource, "--id", "shared-source"]);
  check("F2 --from-dir: a skill folder another user can change is refused", fdRelative ? ss.status === 0 : ss.status !== 0 && /can be changed by another user/.test(ss.out) && !existsSync(draftDir(SKILLS, "shared-source")), ss.out.trim().split("\n").slice(-1)[0]);
  chmodSync(sharedSource, 0o755);
  rmSync(draftDir(SKILLS, "shared-source"), { recursive: true, force: true });
  // The files folder itself is checked again at the end like every other folder.
  const rootSwap = fixture("root-swap", { "a.md": "INSIDE" });
  const rs = core.readSkillFilesDir(rootSwap, { hooks: { afterOpenDir: (folder) => {
    if (folder.path !== "") return;
    renameSync(folder.full, `${folder.full}.held`);
    symlinkSync(outside, folder.full);
  } } });
  check("F2 the files folder swapped for a link after it is opened is refused", !rs.ok && !outsideMark(rs) && /changed while it was read/.test(rs.error), JSON.stringify(rs).slice(0, 300));
  // A failure after the installed skill was moved aside puts it back, files and all.
  const rskills = join(WORK, "restore-skills");
  core.writeInstalledMindStoneSkill(rskills, { id: "restore", label: "Restore", description: "Restore" }, "# R1", { files: [entry("a.md", "OLD-A")] });
  const rBefore = readFileSync(join(rskills, "restore/skill.json"), "utf8");
  let rThrew = false;
  try {
    core.writeInstalledMindStoneSkill(rskills, { id: "restore", label: "Restore", description: "Restore" }, "# R2", { files: [entry("b.md", "NEW-B")], hooks: { afterMoveOld: () => { throw new Error("injected failure after the move"); } } });
  } catch (error) {
    rThrew = /injected failure after the move/.test(String(error?.message));
  }
  const rBack = existsSync(join(rskills, "restore/files/a.md")) && readFileSync(join(rskills, "restore/files/a.md"), "utf8") === "OLD-A" && !existsSync(join(rskills, "restore/files/b.md")) && readFileSync(join(rskills, "restore/skill.json"), "utf8") === rBefore && readFileSync(join(rskills, "restore/SKILL.md"), "utf8").startsWith("# R1");
  const rDots = readdirSync(rskills).filter((n) => n.startsWith("."));
  check("F2 a failure after the installed skill was moved aside puts it back", rThrew && rBack && rDots.length === 0, `the injected failure was raised: ${rThrew}; put back: ${rBack}; dot folders left: ${rDots.join(",") || "none"}`);
  // Leftovers of an interrupted install are swept once they are a minute old (the sweep's clock is moved on
  // two minutes, since a folder's change time can't be set back), when skills are listed and before an install.
  const sweepDir = join(WORK, "sweep-skills");
  mkdirSync(join(sweepDir, ".install-x-old"), { recursive: true });
  mkdirSync(join(sweepDir, ".replaced-x-old"), { recursive: true });
  core.setInstallSweepClockForTests(() => Date.now() + 120_000);
  try {
    core.discoverMindStoneSkills(sweepDir);
    check("F2 install leftovers older than a minute are swept when skills are listed", !existsSync(join(sweepDir, ".install-x-old")) && !existsSync(join(sweepDir, ".replaced-x-old")), readdirSync(sweepDir).join(","));
    mkdirSync(join(sweepDir, ".install-y-old"), { recursive: true });
    core.writeInstalledMindStoneSkill(sweepDir, { id: "sweeper", label: "S", description: "S" }, "# s");
    check("F2 install leftovers older than a minute are swept before an install", !existsSync(join(sweepDir, ".install-y-old")), readdirSync(sweepDir).join(","));
  } finally {
    core.setInstallSweepClockForTests();
  }
  // On the real clock: a new leftover stays, and so does a folder moved aside just now whose modification
  // time is old (an install's old skill, renamed while the install runs).
  const ageDir = join(WORK, "sweep-age");
  mkdirSync(join(ageDir, ".install-x-new"), { recursive: true });
  mkdirSync(join(ageDir, "old-skill"), { recursive: true });
  const longAgo = new Date(Date.now() - 600_000);
  utimesSync(join(ageDir, "old-skill"), longAgo, longAgo);
  renameSync(join(ageDir, "old-skill"), join(ageDir, ".replaced-z-now"));
  core.discoverMindStoneSkills(ageDir);
  check("F2 a leftover is aged from its last change or rename, not its modification time alone", existsSync(join(ageDir, ".install-x-new")) && existsSync(join(ageDir, ".replaced-z-now")), readdirSync(ageDir).join(","));
  rmSync(draftDir(SKILLS, "text-ok"), { recursive: true, force: true });
});

// ---------------------------------------------------------------- F3: the mirror
attempt("F3 mirror", () => {
  const dataDir = join(WORK, "m-data");
  const skills = join(dataDir, "skills");
  const mirror = join(WORK, "m-mirror");
  const logs = [];
  const log = (line) => logs.push(line);
  const install = (id, files, md = `# ${id}\nRead references/x.md.\n`) => core.writeInstalledMindStoneSkill(skills, { id, label: id, description: id }, md, { files });
  install("mirror-one", [entry("references/x.md", "MIRROR-X"), entry("scripts/run.py", "print(1)\n")]);
  install("text-only", undefined);
  const root = core.checkSkillFilesMirrorRoot(mirror, { dataDir, skillsDir: skills, create: true });
  check("F3 an empty folder is managed, and marked", root.ok && existsSync(join(mirror, core.SKILL_FILES_MIRROR_MARKER)), JSON.stringify(root));
  let state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: new Map(), full: true, log });
  const got = tree(mirror).filter((p) => p !== core.SKILL_FILES_MIRROR_MARKER);
  const want = ["mirror-one/", "mirror-one/SKILL.md", "mirror-one/references/", "mirror-one/references/x.md", "mirror-one/scripts/", "mirror-one/scripts/run.py"];
  const modes = ["mirror-one", "mirror-one/references", "mirror-one/scripts"].map((p) => statSync(join(mirror, p)).mode & 0o777).concat(["mirror-one/SKILL.md", "mirror-one/references/x.md", "mirror-one/scripts/run.py"].map((p) => statSync(join(mirror, p)).mode & 0o777));
  const anyLink = tree(mirror).some((p) => lstatSync(join(mirror, p.replace(/\/$/, ""))).isSymbolicLink());
  check("F3 the mirror holds exactly SKILL.md and the files", JSON.stringify(got) === JSON.stringify(want)
    && readFileSync(join(mirror, "mirror-one/SKILL.md"), "utf8") === readFileSync(join(skills, "mirror-one/SKILL.md"), "utf8")
    && readFileSync(join(mirror, "mirror-one/references/x.md"), "utf8") === "MIRROR-X"
    && JSON.stringify(modes) === JSON.stringify([0o755, 0o755, 0o755, 0o644, 0o644, 0o644]) && !anyLink, `${JSON.stringify(got)} modes ${modes.map((m) => m.toString(8))}`);
  check("F3 a text-only skill is not mirrored", !existsSync(join(mirror, "text-only")));
  // Tampered on disk after install: withdrawn, with the reason logged, never left stale.
  writeFileSync(join(skills, "mirror-one/files/references/x.md"), "MIRROR-Y");
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, full: true, log });
  check("F3 a tampered installed file is not published", !existsSync(join(mirror, "mirror-one")) && state.refused.some((r) => r.id === "mirror-one") && logs.some((l) => l.includes('"mirror-one" is not published') && l.includes("changed after it was checked")), JSON.stringify(state.refused));
  writeFileSync(join(skills, "mirror-one/files/references/x.md"), "MIRROR-X");
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 control: put right, it is published again", existsSync(join(mirror, "mirror-one/references/x.md")));
  // Disabled: withdrawn. Enabled: back.
  core.setMindStoneSkillDisabled(skills, "mirror-one", true);
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 a disabled skill's files are withdrawn", !existsSync(join(mirror, "mirror-one")) && !state.published.has("mirror-one"));
  core.setMindStoneSkillDisabled(skills, "mirror-one", false);
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 an enabled skill's files come back", existsSync(join(mirror, "mirror-one/references/x.md")) && state.published.has("mirror-one"));
  writeFileSync(join(skills, core.DISABLED_SKILLS_FILE), "not json");
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 an unreadable disabled list publishes none", !existsSync(join(mirror, "mirror-one")));
  rmSync(join(skills, core.DISABLED_SKILLS_FILE));
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  // A new version is copied again on a tick.
  install("mirror-one", [entry("references/x.md", "MIRROR-V2")]);
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 a new version replaces the copy on a tick", readFileSync(join(mirror, "mirror-one/references/x.md"), "utf8") === "MIRROR-V2" && !existsSync(join(mirror, "mirror-one/scripts")));
  // Foreign entries go; what a link points at stays.
  const sentinelDir = join(WORK, "m-sentinel");
  mkdirSync(sentinelDir, { recursive: true });
  writeFileSync(join(sentinelDir, "keep.txt"), "SENTINEL-KEEP");
  writeFileSync(join(mirror, "stray.txt"), "x");
  mkdirSync(join(mirror, ".staging-x"), { recursive: true });
  writeFileSync(join(mirror, ".staging-x/half.md"), "x");
  symlinkSync(sentinelDir, join(mirror, "evil"));
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 foreign entries are removed, their targets untouched", !existsSync(join(mirror, "stray.txt")) && !existsSync(join(mirror, ".staging-x")) && !lstatExists(join(mirror, "evil")) && readFileSync(join(sentinelDir, "keep.txt"), "utf8") === "SENTINEL-KEEP" && existsSync(join(mirror, core.SKILL_FILES_MIRROR_MARKER)), tree(mirror).join(","));
  // A link named like a published id, put there after it was published: replaced by a real copy.
  rmSync(join(mirror, "mirror-one"), { recursive: true, force: true });
  symlinkSync(sentinelDir, join(mirror, "mirror-one"));
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 a link named as a skill id is replaced, its target untouched", lstatSync(join(mirror, "mirror-one")).isDirectory() && existsSync(join(mirror, "mirror-one/references/x.md")) && readdirSync(sentinelDir).join(",") === "keep.txt" && readFileSync(join(sentinelDir, "keep.txt"), "utf8") === "SENTINEL-KEEP", tree(mirror).join(","));
  // A skill whose manifest is malformed doesn't load, so it is never mirrored.
  mkdirSync(join(skills, "broken-manifest/files"), { recursive: true });
  writeFileSync(join(skills, "broken-manifest/skill.json"), JSON.stringify({ id: "broken-manifest", label: "b", description: "b", files: [{ path: "../x", size: 1, sha256: sha("x") }] }));
  writeFileSync(join(skills, "broken-manifest/SKILL.md"), "# b\n");
  writeFileSync(join(skills, "broken-manifest/files/x"), "x");
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 a skill with a malformed manifest is not published", !existsSync(join(mirror, "broken-manifest")));
  rmSync(join(skills, "broken-manifest"), { recursive: true, force: true });
  // Uninstalled: removed.
  core.uninstallMindStoneSkill(skills, "mirror-one");
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  check("F3 uninstall removes the mirror", !existsSync(join(mirror, "mirror-one")) && !state.published.has("mirror-one"));
  // An installed SKILL.md that is a link: the sandbox's copy never reads through it.
  writeFileSync(join(WORK, "outside-skill.md"), "# OUTSIDE-SKILL-MD\n");
  core.writeInstalledMindStoneSkill(skills, { id: "md-link", label: "m", description: "m" }, "# m", { files: [entry("a.md", "A")] });
  rmSync(join(skills, "md-link/SKILL.md"));
  symlinkSync(join(WORK, "outside-skill.md"), join(skills, "md-link/SKILL.md"));
  state = core.reconcileSkillFilesMirror({ mirrorDir: mirror, skillsDir: skills, dataDir, published: state.published, log });
  const mdLeak = existsSync(join(mirror, "md-link")) && tree(join(mirror, "md-link")).some((p) => !p.endsWith("/") && readFileSync(join(mirror, "md-link", p), "utf8").includes("OUTSIDE-SKILL-MD"));
  check("F3 an installed SKILL.md that is a link is not published", !existsSync(join(mirror, "md-link")) && !mdLeak && state.refused.some((r) => r.id === "md-link"), JSON.stringify(state.refused));
  core.uninstallMindStoneSkill(skills, "md-link");
  // The mirror checks the ids it is given (#396 adds callers): only a skill id names a folder there.
  const outsideIds = join(WORK, "m-ids");
  mkdirSync(outsideIds, { recursive: true });
  writeFileSync(join(outsideIds, core.SKILL_FILES_MIRROR_MARKER), "marker");
  const goodSkill = join(skills, "id-check");
  core.writeInstalledMindStoneSkill(skills, { id: "id-check", label: "i", description: "i" }, "# i", { files: [entry("a.md", "A")] });
  const manifestI = core.loadMindStoneSkillArtifact(skills, "id-check", "installed").skill.artifact.files;
  const wanted = new Map([["../escaped", { dir: goodSkill, manifest: manifestI, fingerprint: "f" }], [".hidden", { dir: goodSkill, manifest: manifestI, fingerprint: "f" }], ["id-check", { dir: goodSkill, manifest: manifestI, fingerprint: "f" }]]);
  const idPass = core.syncSkillFilesMirror({ mirrorDir: outsideIds, skillsDir: skills, dataDir, wanted, published: new Map(), log });
  check("F3 the mirror refuses a skill id that isn't one", !existsSync(join(WORK, "escaped")) && !existsSync(join(outsideIds, ".hidden")) && existsSync(join(outsideIds, "id-check/a.md")) && idPass.refused.filter((x) => x.id === "../escaped" || x.id === ".hidden").length === 2, JSON.stringify(idPass.refused));
  core.uninstallMindStoneSkill(skills, "id-check");
  // A folder that would be inside the data directory is refused before anything is made.
  const wouldBe = join(dataDir, "not-made", "mirror");
  const wb = core.checkSkillFilesMirrorRoot(wouldBe, { dataDir, skillsDir: skills, create: true });
  check("F3 a folder that would be inside the data directory isn't made", !wb.ok && !existsSync(join(dataDir, "not-made")), JSON.stringify(wb));
  // Folders the gateway must not manage: nothing in them is touched.
  const unmarked = join(WORK, "m-unmarked");
  mkdirSync(unmarked, { recursive: true });
  writeFileSync(join(unmarked, "keep.txt"), "KEEP");
  const u = core.checkSkillFilesMirrorRoot(unmarked, { dataDir, skillsDir: skills, create: true });
  check("F3 an unmarked folder is not managed", !u.ok && readdirSync(unmarked).join(",") === "keep.txt", JSON.stringify(u));
  const inside = join(dataDir, "mirror-inside");
  mkdirSync(inside, { recursive: true });
  const i = core.checkSkillFilesMirrorRoot(inside, { dataDir, skillsDir: skills, create: true });
  check("F3 a folder inside the data directory is not managed", !i.ok && /data directory or inside it/.test(i.error) && readdirSync(inside).length === 0, JSON.stringify(i));
  check("F3 the skills directory itself is not managed", !core.checkSkillFilesMirrorRoot(skills, { dataDir: join(WORK, "elsewhere"), skillsDir: skills, create: true }).ok);
  writeFileSync(join(WORK, core.SKILL_FILES_MIRROR_MARKER), "planted");
  const holding = core.checkSkillFilesMirrorRoot(WORK, { dataDir, skillsDir: skills, create: true });
  check("F3 a folder holding the data directory is not managed", !holding.ok && /holds the data directory/.test(holding.error), JSON.stringify(holding));
  rmSync(join(WORK, core.SKILL_FILES_MIRROR_MARKER));
  // The folder is checked on every pass: with the config's skills directory moved onto the mirror, a pass deletes nothing.
  const mirrored = join(WORK, "m-again");
  mkdirSync(mirrored, { recursive: true });
  writeFileSync(join(mirrored, core.SKILL_FILES_MIRROR_MARKER), "marker");
  mkdirSync(join(mirrored, "a-skill"), { recursive: true });
  writeFileSync(join(mirrored, "a-skill/skill.json"), "{}");
  let passThrew = false;
  try {
    core.reconcileSkillFilesMirror({ mirrorDir: mirrored, skillsDir: mirrored, dataDir, published: new Map(), log });
  } catch {
    passThrew = true;
  }
  check("F3 a pass over a folder that has become the skills directory deletes nothing", passThrew && existsSync(join(mirrored, "a-skill/skill.json")));
  check("F3 a relative path is not managed", !core.checkSkillFilesMirrorRoot("relative/mirror", { dataDir, skillsDir: skills, create: true }).ok && !existsSync(join(process.cwd(), "relative")));
});
function lstatExists(path) {
  try {
    lstatSync(path);
    return true;
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------- F5: skill_load's pointer and the cut
attempt("F5", () => {
  const skills = join(WORK, "f5-skills");
  // 47,738 characters with two leading blank lines, like the real qa target's size.
  const lines = ["", ""];
  let n = 0;
  while (lines.join("\n").length < 47_738 - 80) lines.push(`Line ${++n}: ${"step ".repeat(13).trim()}`);
  let md = lines.join("\n");
  md += "z".repeat(47_738 - md.length);
  const files = [entry("references/guide.md", "GUIDE"), entry("scripts/check.py", "print(2)\n")];
  core.writeInstalledMindStoneSkill(skills, { id: "big-files", label: "Big files", description: "A long skill with files" }, md, { files });
  const loaded = core.loadMindStoneSkillArtifact(skills, "big-files", "installed");
  const fp = core.skillFilesFingerprint(loaded.skill.skillMarkdown, loaded.skill.artifact.files);
  const out = core.loadMindStoneSkillForTurn(skills, "big-files", { files: { root: "/skills", isPublished: (id, f) => id === "big-files" && f === fp } });
  const t = out.text ?? "";
  const pointer = t.indexOf("[This skill's files are in the sandbox, read-only, at /skills/big-files/");
  const instr = t.indexOf("Instructions (SKILL.md):");
  check("F5 the pointer survives the cut", out.ok && out.truncated && pointer !== -1 && instr !== -1 && pointer < instr && t.includes("Files: references/guide.md, scripts/check.py."), t.slice(0, 600));
  const cut = /\[cut at line (\d+) of SKILL\.md: read \/skills\/big-files\/SKILL\.md from line (\d+) \(read's offset\) for the rest\]/.exec(t);
  let lineOk = false;
  if (cut && cut[1] === cut[2]) {
    const lineNo = Number(cut[1]);
    const kept = t.slice(instr + "Instructions (SKILL.md):\n".length, t.indexOf("\n[cut at line"));
    const keptLines = kept.split("\n");
    const fileLines = md.split("\n");
    lineOk = lineNo === 2 + keptLines.length && fileLines[lineNo - 1].startsWith(keptLines.at(-1)) && fileLines[lineNo - 2] === keptLines.at(-2);
  }
  check("F5 the cut line names SKILL.md in the sandbox and the right line", Boolean(cut) && lineOk, cut ? cut[0] : t.slice(-300));
  const none = core.loadMindStoneSkillForTurn(skills, "big-files", {});
  check("F5 without filesRoot: only the sandbox has them", none.ok && none.text.includes("This skill has 2 files, which only the sandbox has; this turn has none") && !none.text.includes("/skills/"), none.text.slice(0, 300));
  const stale = core.loadMindStoneSkillForTurn(skills, "big-files", { files: { root: "/skills", isPublished: () => false } });
  check("F5 not published: no path given", stale.ok && !stale.text.includes("/skills/") && stale.text.includes("only the sandbox has"), stale.text.slice(0, 300));
  const changed = core.loadMindStoneSkillForTurn(skills, "big-files", { files: { root: "/skills", isPublished: (id, f) => f === "0".repeat(64) } });
  check("F5 a copy of another version is not pointed at", changed.ok && !changed.text.includes("/skills/"));
  // More than 30 files: the top-level folders with counts.
  const manyFiles = Array.from({ length: 31 }, (_, i) => entry(`refs/r${i}.md`)).concat([entry("top.md")]);
  core.writeInstalledMindStoneSkill(skills, { id: "many-files", label: "Many", description: "Many" }, "# many", { files: manyFiles });
  const ml = core.loadMindStoneSkillArtifact(skills, "many-files", "installed");
  const mfp = core.skillFilesFingerprint(ml.skill.skillMarkdown, ml.skill.artifact.files);
  const many = core.loadMindStoneSkillForTurn(skills, "many-files", { files: { root: "/skills", isPublished: (id, f) => f === mfp } });
  const fullPrompt = core.buildMindStoneSkillsPrompt(skills, { only: ["many-files"] }).promptText;
  check("F5 the full prompt form says the files are only in the sandbox", fullPrompt.includes("This skill has 32 files, which only the sandbox has") && !fullPrompt.includes("/skills/"), fullPrompt.slice(0, 400));
  check("F5 past 30 files, the folders are counted", many.text.includes("Top level: refs/ (31 files), top.md.") && !many.text.includes("refs/r0.md"), many.text.slice(0, 500));
  // A text-only skill renders byte for byte as the render before #403 (a copy of it, here).
  const contained = (text) => text.replace(/<\/(skill|mindstone-skills)\b/gi, "</ $1");
  const oldRender = (artifact, skillMarkdown, options = {}) => {
    const list = (title, items) => (items && items.length ? [`${title}:`, ...items.map((item) => `- ${item}`)] : []);
    const body = skillMarkdown.trim();
    const fields = body === core.skillOutlineMarkdown(artifact).trim() ? [body] : [`Label: ${artifact.label}`, `Description: ${artifact.description}`, ...(artifact.goal ? [`Goal: ${artifact.goal}`] : []), ...list("When to use", artifact.whenToUse), ...list("Outputs", artifact.outputs), ...list("Safety notes", artifact.safetyNotes), "Instructions (SKILL.md):", body];
    let text = fields.join("\n");
    if (options.maxChars !== undefined && text.length > options.maxChars) text = `${text.slice(0, options.maxChars)}\n[The rest of this skill's text is cut: it is longer than ${options.maxChars} characters.]`;
    return [`<skill id="${artifact.id}">`, contained(text), "</skill>"].join("\n");
  };
  const plain = { id: "plain", label: "Plain", description: "Plain skill", goal: "G", whenToUse: ["w"], outputs: ["o"], safetyNotes: ["s"] };
  const outline = core.skillOutlineMarkdown(plain);
  const same = [
    [plain, "# Body\n</skill> stays inside\n", {}],
    [plain, outline, {}],
    [plain, "x".repeat(500), { maxChars: 100 }],
    [plain, "y".repeat(500), { maxChars: 100, files: { root: "/skills", available: true } }],
  ].every(([a, m, o]) => core.renderMindStoneSkillForPrompt(a, m, o) === oldRender(a, m, o));
  core.writeInstalledMindStoneSkill(skills, plain, "x".repeat(50_000));
  const viaTool = core.loadMindStoneSkillForTurn(skills, "plain", { files: { root: "/skills", isPublished: () => true } });
  const plainLoaded = core.loadMindStoneSkillArtifact(skills, "plain", "installed");
  check("F5 a text-only skill renders as before", same && viaTool.text.endsWith(oldRender(plainLoaded.skill.artifact, plainLoaded.skill.skillMarkdown, { maxChars: core.SKILL_LOAD_MAX_CHARS })) && !viaTool.text.includes("/skills/"));
});

// ---------------------------------------------------------------- doctor's skills.files check
attempt("F3 doctor says when skills' files can't reach the agent", () => {
  const cfgPath = join(RUNTIME, "mindstone/config.json");
  const original = readFileSync(cfgPath, "utf8");
  core.writeInstalledMindStoneSkill(SKILLS, { id: "doctor-files", label: "Doctor", description: "Doctor" }, "# d", { files: [entry("a.md", "A")] });
  const good = join(WORK, "doctor-mirror");
  mkdirSync(good, { recursive: true });
  const unmarked = join(WORK, "doctor-unmarked");
  mkdirSync(unmarked, { recursive: true });
  writeFileSync(join(unmarked, "keep.txt"), "KEEP");
  const run = (mirror, sandbox) => {
    const config = JSON.parse(original);
    config.sandbox = { enabled: sandbox };
    writeFileSync(cfgPath, JSON.stringify(config, null, 2));
    const env = { ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: RUNTIME };
    delete env.MINDSTONE_SKILL_FILES_DIR;
    if (mirror) env.MINDSTONE_SKILL_FILES_DIR = mirror;
    return core.getMindStoneDoctorReport({ env, inContainer: false }).checks.find((c) => c.id === "skills.files");
  };
  try {
    const none = run(undefined, true);
    check("F3 doctor warns with no skill-files folder", none?.severity === "warn" && /no skill-files folder/.test(none.detail ?? ""), JSON.stringify(none));
    const off = run(good, false);
    check("F3 doctor warns with the sandbox off", off?.severity === "warn" && /sandbox\.enabled is not true/.test(off.detail ?? ""), JSON.stringify(off));
    const bad = run(unmarked, true);
    check("F3 doctor fails on a folder the gateway won't manage", bad?.severity === "fail" && /no \.mindstone-skill-files marker/.test(bad.detail ?? ""), JSON.stringify(bad));
    const ok = run(good, true);
    check("F3 doctor passes with the mount and the sandbox on, and writes nothing", ok?.severity === "pass" && /doctor-files/.test(ok.detail ?? "") && readdirSync(good).length === 0, JSON.stringify(ok));
  } finally {
    writeFileSync(cfgPath, original);
    core.uninstallMindStoneSkill(SKILLS, "doctor-files");
  }
});

// ---------------------------------------------------------------- F6: one module checks every skill file
// Every check on a skill's files lives in packages/mindstone-core/src/skills/code.ts, and every path that reads,
// keeps or serves skill files outside the skill's own folder calls it, never its own copy of the rules (#403;
// #395 relies on it). F6 fails, naming the path, when a listed path stops calling code.ts, and when code outside
// code.ts starts handling skill files itself (a second path).
attempt("F6", () => {
  const read = (file) => readFileSync(join(ROOT, file), "utf8");
  const CORE = "packages/mindstone-core/src";
  const GW = "packages/mindstone-gateway/src/index.ts";
  const FN_END = "\n}\n";
  // name | file | where the path starts | where it ends | the code.ts calls it must make
  const PATHS = [
    ["CLI --from-dir (mindstone skill build)", "packages/mindstone-cli/src/index.ts", 'if (subcommand === "build") {', 'if (subcommand === "files") {', ["readSkillSourceDir(", "buildMindStoneSkillDraft("]],
    ["CLI skill files (prints a skill's manifest and where its files are)", "packages/mindstone-cli/src/index.ts", 'if (subcommand === "files") {', 'if (subcommand === "install") {', ["loadMindStoneSkillArtifact("]],
    ["admin API upload (POST /admin/skills/drafts)", GW, 'url.pathname === "/admin/skills/drafts"', "const skillDraftMatch", ["readSkillDraftBody(", "decodeSkillFilesUpload(", "buildMindStoneSkillDraft("]],
    ["admin API install (POST /admin/skills/<id>/install)", GW, "const skillInstallMatch", "const skillToggleMatch", ["installMindStoneSkill(", "syncSkillFilesNow("]],
    ["admin API read (GET /admin/skills/<id>, the manifest only)", GW, "const skillReadMatch", '"/admin/personas"', ["loadMindStoneSkillArtifact("]],
    ["draft build (buildMindStoneSkillDraft)", `${CORE}/skills/artifacts.ts`, "export function buildMindStoneSkillDraft(", FN_END, ["checkSkillFileSet(", "readSkillFilesDir(", "writeSkillFilesTree("]],
    ["install from a draft (installMindStoneSkill)", `${CORE}/skills/artifacts.ts`, "export function installMindStoneSkill(", FN_END, ["readSkillFilesDir("]],
    ["installed writer (writeInstalledMindStoneSkill)", `${CORE}/skills/artifacts.ts`, "export function writeInstalledMindStoneSkill(", FN_END, ["installedSkillHasFiles(", "checkSkillFileSet(", "writeSkillFilesTree("]],
    ["skill loader (loadMindStoneSkillArtifact)", `${CORE}/skills/artifacts.ts`, "export function loadMindStoneSkillArtifact(", FN_END, ["parseSkillFilesManifest("]],
    ["sandbox mount source (reconcileSkillFilesMirror)", `${CORE}/skills/files-mirror.ts`, "export function reconcileSkillFilesMirror(", FN_END, ["syncSkillFilesMirror("]],
    ["sandbox mount source on the gateway (startSkillFilesSync)", "packages/mindstone-gateway/src/skill-files-sync.ts", "export function startSkillFilesSync(", FN_END, ["checkSkillFilesMirrorRoot(", "reconcileSkillFilesMirror("]],
    ["the mirror's copy of one skill (syncSkillFilesMirror, in code.ts)", `${CORE}/skills/code.ts`, "function publishOne(", FN_END, ["copySkillForSandbox("]],
    ["the mirror's pass (syncSkillFilesMirror, in code.ts)", `${CORE}/skills/code.ts`, "export function syncSkillFilesMirror(", FN_END, ["checkSkillFilesMirrorRoot("]],
    ["the sandbox copy (copySkillForSandbox, in code.ts)", `${CORE}/skills/code.ts`, "export function copySkillForSandbox(", FN_END, ["readSkillFilesDir(", "readRegularFileNoFollow(", "writeSkillFileEntriesInto("]],
    ["chat proposal approval (skill_install)", `${CORE}/channels/approval-actions.ts`, 'action.kind === "skill_install" && action.skill && options.skillsDir', "writeInstalledMindStoneSkill(", ["installedSkillHasFiles("]],
    ["packs (stagePack)", `${CORE}/packs/lifecycle.ts`, "function stagePack(", FN_END, ["packSkillFileProblem(", "installedSkillHasFiles("]],
    ["doctor (skills.files)", `${CORE}/doctor/doctor.ts`, "const skillsWithFiles", "// Pack checks", ["checkSkillFilesMirrorRoot("]],
  ];
  const regions = [];
  for (const [name, file, start, end, calls] of PATHS) {
    const text = read(file);
    const from = text.indexOf(start);
    const to = from === -1 ? -1 : text.indexOf(end, from + start.length);
    if (from === -1 || to === -1) { check(`F6 ${name} calls code.ts`, false, `can't find it in ${file}`); continue; }
    const body = text.slice(from, to + end.length);
    regions.push({ name, file, from, to: to + end.length });
    const missing = calls.filter((c) => !body.includes(c));
    check(`F6 ${name} calls code.ts`, missing.length === 0, `${file}: no call to ${missing.join(", ")}`);
  }
  // No second path: outside code.ts, nothing handles a skill's files folder itself, and the skill modules hold no
  // file rule of their own.
  const sources = [];
  const walk = (dir) => { for (const e of readdirSync(join(ROOT, dir), { withFileTypes: true })) { const p = `${dir}/${e.name}`; if (e.isDirectory()) walk(p); else if (p.endsWith(".ts") && !p.endsWith(".d.ts")) sources.push(p); } };
  // Every package's sources, not a list of them: a new package is read too.
  for (const pkg of readdirSync(join(ROOT, "packages")).sort()) if (existsSync(join(ROOT, "packages", pkg, "src"))) walk(`packages/${pkg}/src`);
  // Deny by default, read with the TypeScript parser (so no comment or string can hide code from it, and
  // none is mistaken for code). Outside code.ts, each of these fails F6 unless an F6_ALLOW entry allows its
  // line (the file, a short code fragment from the line, not a line number, and the reason):
  // - a "files" path segment in any string or template text ("files", "/files", "x/files/y", `${dir}/files`,
  //   "files/"), whatever builds the path: join, resolve under any alias, path.posix.join, a template,
  //   concatenation, a constant;
  // - a use of code.ts's internals that name or read the files folder (SKILL_FILES_DIRNAME,
  //   readRegularFileNoFollow, writeSkillFileEntriesInto), or a string naming one;
  // - and, with no exception, a renamed import or export of any code.ts internal, or a namespace import of
  //   code.ts itself (an alias would hide every later use).
  const F6_ALLOW = [
    ["packages/mindstone-gateway/src/file-store.ts", 'join(dataDir, "files")', "the gateway's own file store for share_file (#219), <dataDir>/files, not skill files"],
    ["packages/mindstone-gateway/src/file-store.ts", "`/api/mindstone/files/${meta.id}/${name}`", "the Console's download URL for a stored file (#219), not a disk path"],
    ["packages/mindstone-gateway/src/admin-api.ts", '"file", "files", "path"', "a config key suffix that marks a value as a reference (secrets redaction), not a path"],
    ["packages/mindstone-gateway/src/api-error-codes.ts", 'family: "/admin/files"', "a route family's name in the list of error codes (#845), not a path that is read"],
    ["packages/mindstone-core/src/paths/agent.ts", '"todos", "files", "console"', "a User agent's own store entries (#391): its files folder is that agent's share_file store (#219), not skill files"],
    [`${CORE}/skills/artifacts.ts`, "readSkillFilesDir(join(previous.skill.dir, SKILL_FILES_DIRNAME), { expect:", "the draft build's carry-forward, read through code.ts against the previous skill's manifest"],
    [`${CORE}/skills/artifacts.ts`, "readSkillFilesDir(join(draftsDir, skillId, SKILL_FILES_DIRNAME), { expect:", "install from a draft, read through code.ts against the draft's manifest"],
    ["packages/mindstone-cli/src/index.ts", 'if (subcommand === "files") {', "the CLI subcommand's name, `mindstone skill files`, not a path"],
    ["packages/mindstone-cli/src/index.ts", 'in ${loaded.skill.dir}/files` : ""', "`skill files` prints where a skill's files are (printed, not read)"],
    ["packages/mindstone-gateway/src/index.ts", "const skillFilesDir = process.env.MINDSTONE_SKILL_FILES_DIR;", "the gateway hands the folder to startSkillFilesSync, which checks it with code.ts before managing it"],
    ["packages/mindstone-gateway/src/index.ts", "...(env.MINDSTONE_SKILL_FILES_DIR ? { skillFiles: true } : {})", "tells the sandbox tools that /skills is mounted; reads nothing"],
    ["packages/mindstone-gateway/src/index.ts", "!env.MINDSTONE_SKILL_FILES_DIR) return {};", "skillFilesAccessForTurn: whether a turn may be pointed at /skills; reads nothing"],
    [`${CORE}/doctor/doctor.ts`, "const mirror = env.MINDSTONE_SKILL_FILES_DIR;", "doctor's skills.files check, which judges the folder with code.ts's checkSkillFilesMirrorRoot"],
  ];
  const INTERNALS = new Set(["SKILL_FILES_DIRNAME", "SKILL_FILES_LIMITS", "SKILL_FILES_MIRROR_MARKER", "readRegularFileNoFollow", "writeSkillFileEntriesInto", "copySkillForSandbox", "syncSkillFilesMirror", "readSkillFilesDir", "checkSkillFileSet", "decodeSkillFilesUpload", "validateSkillFilePath", "parseSkillFilesManifest", "installedSkillHasFiles", "packSkillFileProblem", "readSkillSourceDir", "skillFilesFingerprint", "checkSkillFilesMirrorRoot", "writeSkillFilesTree"]);
  // Names that reach skill files' folders or the sandbox's copy of them, as identifiers or as strings.
  const FOLDER_NAMERS = new Set(["SKILL_FILES_DIRNAME", "readRegularFileNoFollow", "writeSkillFileEntriesInto", "MINDSTONE_SKILL_FILES_DIR", "SKILL_FILES_MIRROR_MARKER"]);
  // How many nodes each entry allowed: each must allow exactly one.
  const allowUsed = new Map();
  /** What F6 refuses in one source file: [file:line: code, why]. */
  const unlistedFilesPaths = (file, raw) => {
    const sf = ts.createSourceFile(file, raw, ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
    const rawLines = raw.split("\n");
    const out = [];
    const report = (node, why, allowable = true) => {
      const position = sf.getLineAndCharacterOfPosition(node.getStart(sf));
      const line = position.line + 1;
      const lineText = rawLines[line - 1] ?? "";
      if (allowable) {
        // Allowed only when the node itself starts inside the entry's fragment on that line, not anywhere on it.
        const covers = (fragment) => {
          for (let at = lineText.indexOf(fragment); at !== -1; at = lineText.indexOf(fragment, at + 1)) {
            if (position.character >= at && position.character < at + fragment.length) return true;
          }
          return false;
        };
        const allowed = F6_ALLOW.findIndex(([f, fragment]) => f === file && covers(fragment));
        if (allowed !== -1) { allowUsed.set(allowed, (allowUsed.get(allowed) ?? 0) + 1); return; }
      }
      const where = `${file}:${line}: ${lineText.trim().slice(0, 110)} (${why})`;
      if (!out.includes(where)) out.push(where);
    };
    const isFilesSegment = (text) => /(^|\/)files(\/|$)/.test(text);
    const visit = (node) => {
      if (ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node) || ts.isTemplateHead(node) || ts.isTemplateMiddle(node) || ts.isTemplateTail(node)) {
        const parent = node.parent;
        const moduleName = parent && (ts.isImportDeclaration(parent) || ts.isExportDeclaration(parent)) && parent.moduleSpecifier === node;
        if (!moduleName && isFilesSegment(node.text)) report(node, 'a path to a "files" folder');
        if (!moduleName && FOLDER_NAMERS.has(node.text)) report(node, `a string naming ${node.text}`);
        if (!moduleName && (node.text === "/skills" || node.text.startsWith("/skills/"))) report(node, "the sandbox's /skills path");
      } else if (ts.isImportSpecifier(node) || ts.isExportSpecifier(node)) {
        const original = (node.propertyName ?? node.name).text;
        if (INTERNALS.has(original) && node.propertyName && node.propertyName.text !== node.name.text) report(node, `${original} imported or exported under another name`, false);
        return; // a plain import of a name is not a use of it
      } else if (ts.isNamespaceImport(node)) {
        const declaration = node.parent?.parent;
        const from = declaration && ts.isImportDeclaration(declaration) && ts.isStringLiteral(declaration.moduleSpecifier) ? declaration.moduleSpecifier.text : "";
        if (/(^|\/)skills\/code(\.js)?$|^\.\/code(\.js)?$/.test(from)) report(node, "a namespace import of code.ts", false);
      } else if (ts.isIdentifier(node) && FOLDER_NAMERS.has(node.text)) {
        report(node, `a use of ${node.text}`);
      }
      ts.forEachChild(node, visit);
    };
    visit(sf);
    return out;
  };
  const strays = [];
  for (const file of sources) {
    if (file.endsWith("/skills/code.ts")) continue;
    strays.push(...unlistedFilesPaths(file, read(file)));
  }
  const howToFix = "if this is a skill's files, call packages/mindstone-core/src/skills/code.ts (and list the path in F6's PATHS); if it is not a skill's files folder, add an F6_ALLOW entry in scripts/smoke-skill-files-core.mjs (file, a code fragment from the line, and the reason); never import code.ts's internals under another name";
  check("F6 nothing outside the listed paths touches a skill's files folder", strays.length === 0, `${strays.length} unlisted: ${strays.join(" | ")}`);
  if (strays.length > 0) console.log(`  ${howToFix}`);
  const notOne = F6_ALLOW.map((entry, i) => [entry, allowUsed.get(i) ?? 0]).filter(([, n]) => n !== 1).map(([[f, fragment], n]) => `${f}: ${fragment} (allows ${n})`);
  check("F6 every allow-list entry allows exactly one node", notOne.length === 0, `each entry must name one node: remove a stale one, or make an entry's fragment name one node: ${notOne.join(" | ")}`);
  // Controls: a new, unlisted "files" path that has nothing to do with skills still fails (the intended
  // friction); a comment opener inside a string hides nothing; an alias fails.
  const control = unlistedFilesPaths("packages/mindstone-gateway/src/control-uploads.ts", 'import { readdirSync } from "node:fs";\nimport { join } from "node:path";\nconst glob = "/*";\nexport function listUploads(dir: string): string[] {\n  return readdirSync(join(dir, "files"));\n}\n');
  check("F6 control: a new non-skill \"files\" path fails until it has an allow-list entry", control.length === 1 && control[0].startsWith("packages/mindstone-gateway/src/control-uploads.ts:5:"), JSON.stringify(control));
  const sameLine = unlistedFilesPaths("packages/mindstone-gateway/src/file-store.ts", 'import { join } from "node:path";\nexport const both = (dataDir: string, skillDir: string) => [join(dataDir, "files"), join(skillDir, "files")];\n');
  check("F6 control: an allow-list entry allows only the node it names, not the rest of its line", sameLine.length === 1 && sameLine[0].startsWith("packages/mindstone-gateway/src/file-store.ts:2:"), JSON.stringify(sameLine));
  const alias = unlistedFilesPaths("packages/mindstone-gateway/src/control-alias.ts", 'import { SKILL_FILES_DIRNAME as D } from "@mindstone-agent/core";\nexport const where = (dir: string) => dir + "/" + D;\n');
  check("F6 control: a renamed import of a code.ts internal fails", alias.length === 1 && /imported or exported under another name/.test(alias[0]), JSON.stringify(alias));
  const ruleTokens = [/isSymbolicLink\(/, /\.nlink\b/, /O_NOFOLLOW/, /opendirSync\(/, /copyFileSync\(/, /cpSync\(/, /createReadStream\(/, /fstatSync\(/, /createHash\(/, /SKILL_FILES_LIMITS\.max(?!RequestBytes)/];
  const skillModules = [`${CORE}/skills/artifacts.ts`, `${CORE}/skills/files-mirror.ts`, `${CORE}/skills/load-tool.ts`, `${CORE}/skills/prompt.ts`, "packages/mindstone-gateway/src/skill-files-sync.ts", "packages/mindstone-gateway/src/skill-tool.ts"];
  const copies = [];
  for (const file of skillModules) {
    const text = read(file);
    for (const token of ruleTokens) if (token.test(text)) copies.push(`${file}: ${token}`);
  }
  for (const r of regions.filter((r) => !r.file.endsWith("/skills/code.ts") && !skillModules.includes(r.file))) {
    const body = read(r.file).slice(r.from, r.to);
    for (const token of ruleTokens) if (token.test(body)) copies.push(`${r.name}: ${token}`);
  }
  check("F6 no skill module or listed path has its own copy of a file rule", copies.length === 0, copies.join(" | "));
  // And by behaviour: the core paths refuse what code.ts refuses.
  const skills = join(WORK, "f6-skills");
  const bad = core.buildMindStoneSkillDraft({ skillsDir: skills, id: "f6", label: "F6", description: "F6", files: [entry("../escape")] });
  check("F6 draft build (buildMindStoneSkillDraft) refuses a bad file", !bad.ok && bad.code === "invalid_files" && !existsSync(join(skills, "drafts/f6")), JSON.stringify(bad));
  let writerCode;
  try { core.writeInstalledMindStoneSkill(skills, { id: "f6", label: "F6", description: "F6" }, "# f6", { files: [entry(".hidden")] }); } catch (error) { writerCode = error?.code; }
  check("F6 installed writer (writeInstalledMindStoneSkill) refuses a bad file", writerCode === "invalid_files" && !existsSync(join(skills, "f6")));
  const src = fixture("f6-copy", { "SKILL.md": "# f6\n", "files/a.md": "A" });
  const manifest = [{ path: "a.md", size: 1, sha256: sha("A") }];
  const out = join(WORK, "f6-out");
  mkdirSync(out, { recursive: true });
  core.copySkillForSandbox(src, manifest, out);
  const out2 = join(WORK, "f6-out2");
  mkdirSync(out2, { recursive: true });
  rmSync(join(src, "files/a.md"));
  symlinkSync(join(WORK, "SENTINEL-SECRET.txt"), join(src, "files/a.md"));
  let copyRefused = false;
  try { core.copySkillForSandbox(src, manifest, out2); } catch (error) { copyRefused = /is a link/.test(String(error?.message)); }
  check("F6 the sandbox copy (copySkillForSandbox) refuses a bad file", readFileSync(join(out, "a.md"), "utf8") === "A" && copyRefused && readdirSync(out2).length === 0);
});

rmSync(WORK, { recursive: true, force: true });
if (failed > 0) {
  console.log(`skill files core checks: ${failed} failed`);
  process.exit(1);
}
console.log("skill files core checks: all passed");
