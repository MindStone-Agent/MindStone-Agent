import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { join, resolve } from "node:path";
import type { MindStoneConfig } from "../config/types.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { INTEGRATION_BUILDER_SKILL, formatIntegrationBuilderSkillMarkdown } from "./integration-builder.js";
import { QA_SKILL, QA_SKILL_VERSION, formatQaSkillMarkdown } from "./qa.js";
import { GODOT_SKILL, GODOT_SKILL_VERSION, formatGodotSkillMarkdown } from "./godot.js";
import { BUSINESS_DEVELOPMENT_SKILLS, BUSINESS_DEVELOPMENT_SKILL_VERSION } from "./business-development.js";
import { PERSONAL_ASSISTANT_SKILLS, PERSONAL_ASSISTANT_SKILL_VERSION } from "./personal-assistant.js";
import { SECURITY_ASSESSMENT_SKILLS, SECURITY_ASSESSMENT_SKILLS_VERSION, securityAssessmentSkillMarkdown } from "./security-assessment.js";
import { GRC_COMPLIANCE_SKILLS, GRC_COMPLIANCE_SKILLS_VERSION, grcComplianceSkillMarkdown } from "./grc-compliance.js";
import type { MindStoneSkillDefinition } from "./types.js";
import { forgetDisabledMindStoneSkill, readDisabledMindStoneSkills } from "./disabled.js";
import {
  SKILL_FILES_DIRNAME,
  SkillFilesError,
  checkSkillFileSet,
  installedSkillHasFiles,
  parseSkillFilesManifest,
  validateSkillId,
  readSkillFilesDir,
  writeSkillFilesTree,
  type SkillFileEntry,
  type SkillFileManifestEntry,
} from "./code.js";

/**
 * On-disk skill artifact layout (issue #13), mirroring the persona package pattern:
 *
 *   <skillsDir>/<id>/skill.json + SKILL.md [+ files/]          installed (approved) skills
 *   <skillsDir>/drafts/<id>/skill.json + SKILL.md [+ files/]   drafts awaiting explicit install
 *
 * `files/` (#403) is optional: a skill's references and scripts, listed with their size and sha256 in
 * skill.json's `files`, checked by skills/code.ts on every way in, and mounted read-only in the sandbox.
 *
 * The draft -> install hop is the named approval boundary: generated skills are
 * never discoverable as installed until an operator promotes them.
 */

export type MindStoneSkillSource = "builtin" | "installed" | "draft";

export type MindStoneSkillArtifact = MindStoneSkillDefinition & {
  version?: string;
  /** Where this artifact came from, e.g. "builtin:integration-builder" or "custom". */
  origin?: string;
  createdAt?: string;
  /** The skill's files (#403): path, size and sha256 of each, sorted by path. Absent or empty: a text-only skill. */
  files?: SkillFileManifestEntry[];
};

export type MindStoneSkill = {
  artifact: MindStoneSkillArtifact;
  source: MindStoneSkillSource;
  dir?: string;
  /** SKILL.md body — the loadable prompt surface for the skill. */
  skillMarkdown?: string;
};

export type MindStoneSkillSummary = {
  id: string;
  label: string;
  description?: string;
  version?: string;
  source: MindStoneSkillSource;
  dir?: string;
  error?: string;
  /** A skill with files (#403): how many, and their bytes in all. Absent on a text-only skill. */
  fileCount?: number;
  fileBytes?: number;
};

export type MindStoneSkillRefStatus = {
  id: string;
  /** `disabled`: installed, but switched off by an admin (#287), so it is not loaded. */
  status: MindStoneSkillSource | "missing" | "disabled";
};

export function skillsDirFromConfig(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): string {
  const resolved = paths ?? runtimePathsFromEnv();
  return resolve(config?.skills?.dir ?? join(resolved.dataDir, "skills"));
}

export function skillDraftsDir(skillsDir: string): string {
  return join(skillsDir, "drafts");
}

export function builtinMindStoneSkills(): MindStoneSkill[] {
  return [
    {
      artifact: { ...INTEGRATION_BUILDER_SKILL, version: "1.0.1", origin: "builtin" },
      source: "builtin",
      skillMarkdown: formatIntegrationBuilderSkillMarkdown(),
    },
    {
      artifact: { ...QA_SKILL, version: QA_SKILL_VERSION, origin: "builtin" },
      source: "builtin",
      skillMarkdown: formatQaSkillMarkdown(),
    },
    {
      artifact: { ...GODOT_SKILL, version: GODOT_SKILL_VERSION, origin: "builtin" },
      source: "builtin",
      skillMarkdown: formatGodotSkillMarkdown(),
    },
    // The built-in personas' skills (Business Development Specialist, Personal Assistant, Security Assessment Analyst,
    // GRC / Compliance Analyst): installed with their persona when the gateway adds it (persona/defaults.ts).
    ...BUSINESS_DEVELOPMENT_SKILLS.map(({ definition, markdown }) => ({
      artifact: { ...definition, version: BUSINESS_DEVELOPMENT_SKILL_VERSION, origin: "builtin" as const },
      source: "builtin" as const,
      skillMarkdown: markdown,
    })),
    ...PERSONAL_ASSISTANT_SKILLS.map(({ definition, markdown }) => ({
      artifact: { ...definition, version: PERSONAL_ASSISTANT_SKILL_VERSION, origin: "builtin" as const },
      source: "builtin" as const,
      skillMarkdown: markdown,
    })),
    ...SECURITY_ASSESSMENT_SKILLS.map((skill): MindStoneSkill => ({
      artifact: { ...skill, version: SECURITY_ASSESSMENT_SKILLS_VERSION, origin: "builtin" },
      source: "builtin",
      skillMarkdown: securityAssessmentSkillMarkdown(skill.id),
    })),
    ...GRC_COMPLIANCE_SKILLS.map((skill): MindStoneSkill => ({
      artifact: { ...skill, version: GRC_COMPLIANCE_SKILLS_VERSION, origin: "builtin" },
      source: "builtin",
      skillMarkdown: grcComplianceSkillMarkdown(skill.id),
    })),
  ];
}

function stringList(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  return value.filter((entry): entry is string => typeof entry === "string" && entry.trim().length > 0);
}

// The skill id rule lives in code.ts (the sandbox's mirror checks ids too); it is re-exported here for its callers.
export { validateSkillId };

export type LoadSkillArtifactResult =
  | { ok: true; skill: MindStoneSkill }
  | { ok: false; skillId: string; error: string };

export function loadMindStoneSkillArtifact(dir: string, skillId: string, source: MindStoneSkillSource): LoadSkillArtifactResult {
  const skillDir = join(dir, skillId);
  const jsonPath = join(skillDir, "skill.json");
  if (!existsSync(jsonPath)) {
    return { ok: false, skillId, error: `skill.json not found at ${jsonPath}` };
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(jsonPath, "utf-8"));
  } catch (error) {
    return { ok: false, skillId, error: `skill.json is not valid JSON: ${error instanceof Error ? error.message : String(error)}` };
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return { ok: false, skillId, error: "skill.json must be an object" };
  }
  const record = parsed as Record<string, unknown>;
  const id = typeof record.id === "string" ? record.id : undefined;
  if (!id) return { ok: false, skillId, error: "skill.json is missing required string field: id" };
  if (id !== skillId) return { ok: false, skillId, error: `skill.json id "${id}" does not match directory name "${skillId}"` };
  const label = typeof record.label === "string" && record.label.trim() ? record.label : undefined;
  if (!label) return { ok: false, skillId, error: "skill.json is missing required string field: label" };
  const description = typeof record.description === "string" && record.description.trim() ? record.description : undefined;
  if (!description) return { ok: false, skillId, error: "skill.json is missing required string field: description" };

  const skillMdPath = join(skillDir, "SKILL.md");
  // An unreadable SKILL.md (permissions, a directory in its place) is this
  // skill's error, never a throw: skills are loaded on every owner turn (#104).
  let skillMarkdown: string | undefined;
  try {
    skillMarkdown = existsSync(skillMdPath) ? readFileSync(skillMdPath, "utf-8") : undefined;
  } catch (error) {
    return { ok: false, skillId, error: `SKILL.md can't be read at ${skillMdPath}: ${error instanceof Error ? error.message : String(error)}` };
  }
  if (!skillMarkdown?.trim()) {
    return { ok: false, skillId, error: `SKILL.md missing or empty at ${skillMdPath}` };
  }
  // The files' manifest (#403): its shape and every path, checked here on each load (never hashed: this
  // runs on every turn). A bad one is this skill's load error, so it is out of the prompt and never mirrored.
  const files = parseSkillFilesManifest(record.files);
  if (!files.ok) return { ok: false, skillId, error: files.error };

  return {
    ok: true,
    skill: {
      artifact: {
        id,
        label,
        description,
        goal: typeof record.goal === "string" && record.goal.trim() ? record.goal : undefined,
        whenToUse: stringList(record.whenToUse),
        outputs: stringList(record.outputs),
        safetyNotes: stringList(record.safetyNotes),
        version: typeof record.version === "string" ? record.version : undefined,
        origin: typeof record.origin === "string" ? record.origin : undefined,
        createdAt: typeof record.createdAt === "string" ? record.createdAt : undefined,
        ...(files.manifest.length > 0 ? { files: files.manifest } : {}),
      },
      source,
      dir: skillDir,
      skillMarkdown,
    },
  };
}

function discoverArtifactDirs(dir: string, source: MindStoneSkillSource): MindStoneSkillSummary[] {
  if (!existsSync(dir)) return [];
  // An install interrupted part-way leaves a dot folder behind; one older than a minute is swept here.
  if (source === "installed") sweepInstallLeftovers(dir);
  const summaries: MindStoneSkillSummary[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    if (source === "installed" && entry.name === "drafts") continue;
    // A folder starting with a dot is never a skill (no id starts with one): an install in progress.
    if (entry.name.startsWith(".")) continue;
    const loaded = loadMindStoneSkillArtifact(dir, entry.name, source);
    if (loaded.ok) {
      summaries.push({
        id: loaded.skill.artifact.id,
        label: loaded.skill.artifact.label,
        description: loaded.skill.artifact.description,
        version: loaded.skill.artifact.version,
        source,
        dir: loaded.skill.dir,
        ...fileCounts(loaded.skill.artifact.files),
      });
    } else {
      summaries.push({ id: entry.name, label: entry.name, source, dir: join(dir, entry.name), error: loaded.error });
    }
  }
  return summaries;
}

/** A skill with files: their count and bytes; nothing for a text-only skill. */
function fileCounts(files: SkillFileManifestEntry[] | undefined): { fileCount?: number; fileBytes?: number } {
  if (!files?.length) return {};
  return { fileCount: files.length, fileBytes: files.reduce((sum, entry) => sum + entry.size, 0) };
}

/** Discover every skill surface: built-ins, installed artifacts, and drafts awaiting approval. */
export function discoverMindStoneSkills(skillsDir: string): MindStoneSkillSummary[] {
  const builtins: MindStoneSkillSummary[] = builtinMindStoneSkills().map((skill) => ({
    id: skill.artifact.id,
    label: skill.artifact.label,
    description: skill.artifact.description,
    version: skill.artifact.version,
    source: "builtin",
  }));
  return [
    ...builtins,
    ...discoverArtifactDirs(skillsDir, "installed"),
    ...discoverArtifactDirs(skillDraftsDir(skillsDir), "draft"),
  ].sort((a, b) => a.id.localeCompare(b.id) || a.source.localeCompare(b.source));
}

/** Load one skill by id: installed wins over draft; built-ins resolve when no artifact shadows them. */
export function loadMindStoneSkill(skillsDir: string, skillId: string): LoadSkillArtifactResult {
  if (existsSync(join(skillsDir, skillId, "skill.json"))) {
    return loadMindStoneSkillArtifact(skillsDir, skillId, "installed");
  }
  if (existsSync(join(skillDraftsDir(skillsDir), skillId, "skill.json"))) {
    return loadMindStoneSkillArtifact(skillDraftsDir(skillsDir), skillId, "draft");
  }
  const builtin = builtinMindStoneSkills().find((skill) => skill.artifact.id === skillId);
  if (builtin) return { ok: true, skill: builtin };
  return { ok: false, skillId, error: `Skill not found: ${skillId} (checked installed, drafts, and built-ins under ${skillsDir})` };
}

export type BuildSkillDraftInput = {
  skillsDir: string;
  /** Seed the draft from a built-in skill (the Integration Builder is the first example). */
  fromBuiltin?: string;
  id?: string;
  label?: string;
  description?: string;
  /** What the skill is for (#104). */
  goal?: string;
  whenToUse?: string[];
  outputs?: string[];
  safetyNotes?: string[];
  skillMarkdown?: string;
  /** The skill's version (the CLI's --from-dir reads it from skill.json); kept as given over a new version. */
  version?: string;
  /**
   * The skill's files (#403), checked by checkSkillFileSet. A list (even an empty one) is exactly those
   * files. Absent on a from-scratch draft carries forward the files of the skill it replaces (the
   * installed one if it loads, otherwise the existing draft), read again against that skill's manifest:
   * the Console's Edit (#287) re-drafts from scratch and must not drop them. Absent from a built-in: none.
   */
  files?: SkillFileEntry[];
  force?: boolean;
  now?: string;
};

export type BuildSkillDraftResult =
  | { ok: true; skillId: string; dir: string; artifact: MindStoneSkillArtifact }
  | { ok: false; error: string; code?: "invalid_files"; path?: string };

/** Generate a skill DRAFT artifact. Drafts are not usable until explicitly installed. */
export type ComposeSkillDraftResult =
  | { ok: true; artifact: MindStoneSkillArtifact; skillMarkdown: string }
  | { ok: false; error: string };

/** A draft's skill.json and SKILL.md, checked but not written anywhere. */
export function composeMindStoneSkillDraft(input: Omit<BuildSkillDraftInput, "skillsDir" | "force">): ComposeSkillDraftResult {
  let artifact: MindStoneSkillArtifact;
  let skillMarkdown: string;

  if (input.fromBuiltin) {
    const builtin = builtinMindStoneSkills().find((skill) => skill.artifact.id === input.fromBuiltin);
    if (!builtin) return { ok: false, error: `Unknown built-in skill: ${input.fromBuiltin}` };
    const id = input.id ?? builtin.artifact.id;
    const idError = validateSkillId(id);
    if (idError) return { ok: false, error: idError };
    artifact = {
      ...builtin.artifact,
      id,
      label: input.label ?? builtin.artifact.label,
      description: input.description ?? builtin.artifact.description,
      goal: input.goal ?? builtin.artifact.goal,
      origin: `builtin:${builtin.artifact.id}`,
      createdAt: input.now,
    };
    skillMarkdown = input.skillMarkdown ?? builtin.skillMarkdown ?? "";
  } else {
    if (!input.id) return { ok: false, error: "Skill id is required (--id or --from-builtin)" };
    const idError = validateSkillId(input.id);
    if (idError) return { ok: false, error: idError };
    if (!input.label?.trim()) return { ok: false, error: "Skill label is required (--label)" };
    if (!input.description?.trim()) return { ok: false, error: "Skill description is required (--description)" };
    artifact = {
      id: input.id,
      label: input.label,
      description: input.description,
      goal: input.goal?.trim() || undefined,
      whenToUse: input.whenToUse ?? [],
      outputs: input.outputs ?? [],
      safetyNotes: input.safetyNotes ?? [],
      version: input.version?.trim() || "0.1.0",
      origin: "custom",
      createdAt: input.now,
    };
    skillMarkdown = input.skillMarkdown ?? skillOutlineMarkdown(artifact);
  }
  return { ok: true, artifact, skillMarkdown };
}

/** The SKILL.md a draft gets when no instructions are given: an outline of its fields. */
export function skillOutlineMarkdown(artifact: MindStoneSkillArtifact): string {
  const list = (items?: string[]) => (items ?? []).map((item) => `- ${item}`);
  return [
    `# ${artifact.label}`,
    "",
    artifact.description,
    "",
    ...(artifact.goal ? ["## Goal", "", artifact.goal, ""] : []),
    ...(artifact.whenToUse?.length ? ["## When to use", "", ...list(artifact.whenToUse), ""] : []),
    ...(artifact.outputs?.length ? ["## Outputs", "", ...list(artifact.outputs), ""] : []),
    ...(artifact.safetyNotes?.length ? ["## Safety notes", "", ...list(artifact.safetyNotes), ""] : []),
  ].join("\n");
}

/** The next patch version of `x.y.z` (a pre-release or build suffix is dropped); anything else is kept as it is. */
function nextPatchVersion(version: string): string {
  const match = /^(\d+)\.(\d+)\.(\d+)(?:[-+].*)?$/.exec(version);
  return match ? `${match[1]}.${match[2]}.${Number(match[3]) + 1}` : version;
}

/** The skill a from-scratch draft replaces: the installed one if it loads, otherwise the existing draft. */
function previousSkill(skillsDir: string, skillId: string): { skill: MindStoneSkill; installed: boolean } | undefined {
  const installed = loadMindStoneSkillArtifact(skillsDir, skillId, "installed");
  if (installed.ok) return { skill: installed.skill, installed: true };
  const draft = loadMindStoneSkillArtifact(skillDraftsDir(skillsDir), skillId, "draft");
  return draft.ok ? { skill: draft.skill, installed: false } : undefined;
}

/**
 * A from-scratch draft written over a skill of the same id is a new version of
 * it (#287: the Console's Edit sends every field from scratch). It keeps the
 * skill's `origin` and `createdAt`; over an installed skill its version is the
 * installed one's next patch version, over a draft (and no installed skill)
 * the draft's own version, unless the draft gives its own version (the CLI's
 * --from-dir, from the folder's skill.json), which is kept. A draft from a
 * built-in, and a new id, are as composed.
 */
function keepSkillLineage(skillsDir: string, artifact: MindStoneSkillArtifact, versionGiven: boolean): MindStoneSkillArtifact {
  const previous = previousSkill(skillsDir, artifact.id);
  if (!previous) return artifact;
  const before = previous.skill.artifact;
  const version = versionGiven ? artifact.version : before.version ? (previous.installed ? nextPatchVersion(before.version) : before.version) : artifact.version;
  return {
    ...artifact,
    ...(version ? { version } : {}),
    ...(before.origin ? { origin: before.origin } : {}),
    ...(before.createdAt ? { createdAt: before.createdAt } : {}),
  };
}

export function buildMindStoneSkillDraft(input: BuildSkillDraftInput): BuildSkillDraftResult {
  const composed = composeMindStoneSkillDraft(input);
  if (!composed.ok) return composed;
  const { skillMarkdown } = composed;
  const artifact = input.fromBuiltin ? composed.artifact : keepSkillLineage(input.skillsDir, composed.artifact, Boolean(input.version?.trim()));
  const draftDir = join(skillDraftsDir(input.skillsDir), artifact.id);
  if (existsSync(join(draftDir, "skill.json")) && !input.force) {
    return { ok: false, error: `Draft already exists at ${draftDir} (use --force to overwrite)` };
  }
  if (existsSync(join(input.skillsDir, artifact.id, "skill.json")) && !input.force) {
    return { ok: false, error: `Skill "${artifact.id}" is already installed at ${join(input.skillsDir, artifact.id)} (use --force to draft over it)` };
  }
  // The files (#403): the ones given, or carried forward from the skill this draft replaces.
  let entries: SkillFileEntry[] = [];
  if (input.files !== undefined) {
    const checked = checkSkillFileSet(input.files);
    if (!checked.ok) return { ok: false, error: checked.error, code: "invalid_files", ...(checked.path !== undefined ? { path: checked.path } : {}) };
    entries = checked.entries;
  } else if (!input.fromBuiltin) {
    const previous = previousSkill(input.skillsDir, artifact.id);
    if (previous?.skill.artifact.files?.length && previous.skill.dir) {
      const carried = readSkillFilesDir(join(previous.skill.dir, SKILL_FILES_DIRNAME), { expect: previous.skill.artifact.files });
      if (!carried.ok) {
        return {
          ok: false,
          code: "invalid_files",
          error: `the ${previous.installed ? "installed skill" : "draft"}'s files don't match its manifest (${carried.error}); send files to replace them`,
        };
      }
      entries = carried.entries;
    }
  }
  const checked = checkSkillFileSet(entries);
  if (!checked.ok) return { ok: false, error: checked.error, code: "invalid_files", ...(checked.path !== undefined ? { path: checked.path } : {}) };
  const { files: _composedFiles, ...withoutFiles } = artifact;
  const written: MindStoneSkillArtifact = { ...withoutFiles, ...(checked.manifest.length > 0 ? { files: checked.manifest } : {}) };
  mkdirSync(draftDir, { recursive: true });
  // The files first, then SKILL.md, then skill.json (which names the files) last.
  writeSkillFilesTree(draftDir, checked.entries);
  writeFileSync(join(draftDir, "SKILL.md"), skillMarkdown.endsWith("\n") ? skillMarkdown : `${skillMarkdown}\n`);
  writeFileSync(join(draftDir, "skill.json"), `${JSON.stringify(written, null, 2)}\n`);
  return { ok: true, skillId: written.id, dir: draftDir, artifact: written };
}

export type InstallSkillResult =
  | { ok: true; skillId: string; dir: string; fileCount: number; fileBytes: number; /** What was installed: each file's path, size and sha256. */ files: SkillFileManifestEntry[] }
  | { ok: false; code: "skill_exists" | "not_found" | "invalid_skill" | "invalid_files"; error: string; path?: string };

/**
 * Promote a draft to installed: the explicit approval step. Validates the draft loads cleanly first, and
 * that its files are exactly the ones its manifest names (#403): a file changed, added or swapped for a
 * link since the draft was built is refused (`invalid_files`), and the installed skill is left as it was.
 */
export function installMindStoneSkill(skillsDir: string, skillId: string, options: { force?: boolean } = {}): InstallSkillResult {
  const draftsDir = skillDraftsDir(skillsDir);
  const loaded = loadMindStoneSkillArtifact(draftsDir, skillId, "draft");
  if (!loaded.ok) {
    const missing = !existsSync(join(draftsDir, skillId, "skill.json"));
    return { ok: false, code: missing ? "not_found" : "invalid_skill", error: `Cannot install ${skillId}: ${loaded.error}` };
  }
  const installedDir = join(skillsDir, skillId);
  if (existsSync(join(installedDir, "skill.json")) && !options.force) {
    return { ok: false, code: "skill_exists", error: `Skill "${skillId}" is already installed at ${installedDir} (use --force to replace)` };
  }
  // A manifest of [] with files in the folder is refused too: those files were never recorded.
  const files = readSkillFilesDir(join(draftsDir, skillId, SKILL_FILES_DIRNAME), { expect: loaded.skill.artifact.files ?? [] });
  if (!files.ok) return { ok: false, code: "invalid_files", error: `Cannot install ${skillId}: ${files.error}`, ...(files.path !== undefined ? { path: files.path } : {}) };
  writeInstalledMindStoneSkill(skillsDir, loaded.skill.artifact, loaded.skill.skillMarkdown ?? "", { files: files.entries });
  rmSync(join(draftsDir, skillId), { recursive: true, force: true });
  return { ok: true, skillId, dir: installedDir, fileCount: files.manifest.length, fileBytes: files.totalBytes, files: files.manifest };
}

/**
 * Write an installed skill directly, without a draft: an approved chat
 * proposal (#104) never touches drafts/, so an admin's draft with the same id
 * is left alone. Replaces an installed skill of that id.
 *
 * `files` (#403) are the skill's files, checked again here with
 * checkSkillFileSet; the manifest written is worked out from them, never taken
 * from `artifact`. Without `files`, a skill that has files is never replaced
 * (SkillFilesError `skill_has_files`): an approved chat proposal, a default or
 * a persona's skill can't silently drop them. Pass `files: []` to mean none.
 */
export function writeInstalledMindStoneSkill(
  skillsDir: string,
  artifact: MindStoneSkillArtifact,
  skillMarkdown: string,
  options: {
    files?: SkillFileEntry[];
    /**
     * Installed off by default (#462): the caller put the id on the off-by-default list first, and a fresh
     * install keeps it there. Without this, a fresh install takes the id off that list, so a skill an admin
     * installs never arrives off because of an old entry.
     */
    offByDefault?: boolean;
    /** Internal, for the smoke's failure tests only. */ hooks?: { beforeSwap?: () => void; afterMoveOld?: () => void };
  } = {},
): string {
  const idError = validateSkillId(artifact.id);
  if (idError) throw new Error(idError);
  const installedDir = join(skillsDir, artifact.id);
  if (options.files === undefined && installedSkillHasFiles(skillsDir, artifact.id)) {
    throw new SkillFilesError(`skill "${artifact.id}" has files, and this would replace it without them; replace it from the CLI or the admin API`, "skill_has_files");
  }
  const checked = checkSkillFileSet(options.files ?? []);
  if (!checked.ok) throw new SkillFilesError(checked.error, "invalid_files", checked.path);
  const { files: _given, ...withoutFiles } = artifact;
  const written: MindStoneSkillArtifact = { ...withoutFiles, ...(checked.manifest.length > 0 ? { files: checked.manifest } : {}) };
  const fresh = !existsSync(join(installedDir, "skill.json"));
  sweepInstallLeftovers(skillsDir);
  // All or nothing: the whole skill (its files, SKILL.md, then skill.json) is written into a new folder
  // beside the installed one, and only then swapped in. A failure part-way leaves the installed skill as it
  // was, files and all. The new folder's name starts with a dot, which is never a skill id.
  mkdirSync(skillsDir, { recursive: true });
  const staging = mkdtempSync(join(skillsDir, `.install-${artifact.id}-`));
  let old: string | undefined;
  try {
    chmodSync(staging, 0o755);
    writeSkillFilesTree(staging, checked.entries);
    writeFileSync(join(staging, "SKILL.md"), skillMarkdown.endsWith("\n") ? skillMarkdown : `${skillMarkdown}\n`);
    writeFileSync(join(staging, "skill.json"), `${JSON.stringify(written, null, 2)}\n`);
    options.hooks?.beforeSwap?.();
    if (pathPresent(installedDir)) {
      old = join(skillsDir, `.replaced-${artifact.id}-${randomBytes(6).toString("hex")}`);
      renameSync(installedDir, old);
      options.hooks?.afterMoveOld?.();
    }
    renameSync(staging, installedDir);
  } catch (error) {
    rmSync(staging, { recursive: true, force: true });
    if (old && !pathPresent(installedDir)) renameSync(old, installedDir);
    throw error;
  }
  if (old) rmSync(old, { recursive: true, force: true });
  // A fresh install starts enabled: an old entry for an id that was removed
  // without an uninstall (by hand, or by a pack) doesn't disable it (#287).
  // Replacing an installed skill keeps whatever it was: a new version of a
  // disabled skill stays disabled until an admin enables it.
  // A fresh install starts on (#462) unless the caller installs it off by default.
  if (fresh) forgetDisabledMindStoneSkill(skillsDir, artifact.id, { keepOffByDefault: options.offByDefault === true });
  return installedDir;
}

/** How old an install's leftover folder must be before it is swept: no install takes this long. */
const INSTALL_LEFTOVER_AGE_MS = 60_000;

let installSweepClock: () => number = () => Date.now();
/** Internal, for the smoke only: the clock the leftover sweep judges age by (none restores the real one). */
export function setInstallSweepClockForTests(clock?: () => number): void {
  installSweepClock = clock ?? (() => Date.now());
}

/**
 * Remove `.install-*` and `.replaced-*` folders older than a minute from the skills directory: what an
 * install interrupted part-way (a crash, a kill) leaves. Swept when skills are listed and before an
 * install. Best effort; a newer one may be an install running now, and is left alone.
 */
export function sweepInstallLeftovers(skillsDir: string, now = installSweepClock()): string[] {
  const swept: string[] = [];
  let names: string[];
  try {
    names = readdirSync(skillsDir);
  } catch {
    return swept;
  }
  for (const name of names) {
    if (!name.startsWith(".install-") && !name.startsWith(".replaced-")) continue;
    try {
      const stat = lstatSync(join(skillsDir, name));
      // Age from the later of its last change and last rename: renaming a folder (as an install moves the
      // old skill aside) keeps its modification time but updates its change time.
      if (now - Math.max(stat.mtimeMs, stat.ctimeMs) < INSTALL_LEFTOVER_AGE_MS) continue;
      rmSync(join(skillsDir, name), { recursive: true, force: true });
      swept.push(name);
    } catch {
      // Left for the next sweep.
    }
  }
  return swept;
}

/** Anything at `path`, a dangling link included. */
function pathPresent(path: string): boolean {
  try {
    lstatSync(path);
    return true;
  } catch {
    return false;
  }
}

export type UninstallSkillResult =
  | { ok: true; skillId: string }
  | { ok: false; code: "invalid_id" | "not_found" | "unsafe_path"; error: string };

/**
 * Uninstall one skill (#117): delete its installed folder, `<skillsDir>/<id>`.
 * The folder is found from the id alone, and only a real folder directly
 * inside the skills directory is removed: a link is refused, since its real
 * path is somewhere else. Drafts, other skills and the built-ins are not
 * touched, so the skill can be installed again from a draft. A folder the
 * list shows as installed but broken can be removed too. The errors returned
 * name no host path.
 */
export function uninstallMindStoneSkill(skillsDir: string, skillId: string): UninstallSkillResult {
  const idError = validateSkillId(skillId);
  if (idError) return { ok: false, code: "invalid_id", error: idError };
  const notFound: UninstallSkillResult = { ok: false, code: "not_found", error: `no installed skill named "${skillId}"` };
  const dir = join(skillsDir, skillId);
  try {
    // Named exactly this in the directory's own listing: on a file system
    // that ignores case, a folder under another spelling is not this skill.
    if (!existsSync(skillsDir) || !readdirSync(skillsDir).includes(skillId)) return notFound;
    if (realpathSync(dir) !== join(realpathSync(skillsDir), skillId)) {
      return { ok: false, code: "unsafe_path", error: `the folder of skill "${skillId}" is a link, not a folder in the skills directory; remove it on the host` };
    }
    if (!lstatSync(dir).isDirectory()) return notFound;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return notFound;
    throw error;
  }
  rmSync(dir, { recursive: true, force: true });
  // Uninstalled is not disabled: the list forgets it (#287).
  forgetDisabledMindStoneSkill(skillsDir, skillId);
  return { ok: true, skillId };
}

/** Resolve persona/workflow skills[] references against the discoverable skill surfaces. */
export function resolveSkillRefs(ids: string[], skillsDir: string): MindStoneSkillRefStatus[] {
  const summaries = discoverMindStoneSkills(skillsDir);
  const disabled = readDisabledMindStoneSkills(skillsDir);
  return ids.map((id) => {
    const matches = summaries.filter((summary) => summary.id === id && !summary.error);
    const installed = matches.find((summary) => summary.source === "installed");
    const builtin = matches.find((summary) => summary.source === "builtin");
    const draft = matches.find((summary) => summary.source === "draft");
    const resolved = installed ?? builtin ?? draft;
    if (installed && (!disabled.ok || disabled.ids.has(id))) return { id, status: "disabled" };
    return { id, status: resolved ? resolved.source : "missing" };
  });
}
