/**
 * Skills installed by default (#342 item 4, #462). Every built-in skill is installed once; only `qa` is on
 * (#462: QA is the one built-in on by default). The others are installed off by default
 * (disabled.json's `offByDefault`): out of every turn until an Admin turns one on with Enable, or a persona or
 * workflow step whose list names it answers.
 *
 * Each built-in is installed once and remembered in `<skillsDir>/defaults-seeded.json`: an admin who uninstalls
 * one later keeps it uninstalled, a disabled one stays disabled, and a skill already installed under the same id
 * (a custom one, or a built-in an earlier release installed and turned on) is left exactly as it is, on or off,
 * and counted as seeded. A built-in the caller says was uninstalled before (the admin audit log, on an install
 * from before this file) counts as seeded too. So an upgrade never turns a skill off.
 *
 * `qa`, which goes in on, is skipped (and not remembered, so a later start tries again) when it would push an
 * installed skill out of the skills prompt budget (or skills are over it already). The budget is measured in the
 * form the install's turns use (`loadOnDemand`, #342 item 5). The skills that go in off take no room on any turn
 * until they are turned on.
 *
 * The policy marker (#462), `<skillsDir>/defaults-policy.json`, is written once, at the first start of a release
 * with this rule, before anything is seeded: it records which built-ins other than `qa` were on then. A fresh
 * install has none; an install upgraded from a release that turned the persona skills on lists them, and the
 * Console's Skills page offers to turn those back to the default.
 */
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { builtinMindStoneSkills, discoverMindStoneSkills, loadMindStoneSkillArtifact, validateSkillId, writeInstalledMindStoneSkill } from "./artifacts.js";
import { readDisabledMindStoneSkills, setMindStoneSkillsOffByDefault } from "./disabled.js";
import { buildMindStoneSkillsPrompt, renderMindStoneSkillCatalogEntry, renderMindStoneSkillForPrompt } from "./prompt.js";

/** The built-in skills every install starts with, on. Every other built-in is installed off by default (#462). */
export const DEFAULT_SKILL_IDS: readonly string[] = ["qa"];

function seededFile(skillsDir: string): string {
  return join(skillsDir, "defaults-seeded.json");
}

/** The defaults already seeded here (installed once, whatever became of them since). */
export function readSeededDefaultSkills(skillsDir: string): string[] {
  try {
    const parsed = JSON.parse(readFileSync(seededFile(skillsDir), "utf8")) as { seeded?: unknown };
    return Array.isArray(parsed.seeded) ? parsed.seeded.filter((id): id is string => typeof id === "string") : [];
  } catch {
    return [];
  }
}

export type SeedDefaultSkillsOptions = {
  /** True when this default was uninstalled here before (the admin audit log says so): it is not installed again. */
  uninstalledBefore?: (id: string) => boolean;
  /** The install's turns load skills on demand (skillsLoadOnDemand): the budget is the catalog's. Absent: the full form. */
  loadOnDemand?: boolean;
};

export type SeedDefaultSkillsResult = {
  /** Installed now, on (`qa`). */
  installed: string[];
  /** Installed now, off by default (#462). */
  installedOff: string[];
  seeded: string[];
  /** Defaults left out this time, with why; not remembered, so a later start tries again. */
  skipped: { id: string; reason: "over_budget" }[];
};

/** Installs each default not seeded before; returns the ids installed now. Never replaces an installed skill. */
export function seedDefaultMindStoneSkills(skillsDir: string, options: SeedDefaultSkillsOptions = {}): SeedDefaultSkillsResult {
  const before = readSeededDefaultSkills(skillsDir);
  const seeded = new Set(before);
  const installed: string[] = [];
  const installedOff: string[] = [];
  const skipped: SeedDefaultSkillsResult["skipped"] = [];
  const builtins = builtinMindStoneSkills();
  const remember = () => {
    if (seeded.size === readSeededDefaultSkills(skillsDir).length) return;
    mkdirSync(skillsDir, { recursive: true });
    const temp = `${seededFile(skillsDir)}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
    writeFileSync(temp, `${JSON.stringify({ seeded: [...seeded].sort() }, null, 2)}\n`, { mode: 0o600 });
    renameSync(temp, seededFile(skillsDir));
  };
  for (const id of DEFAULT_SKILL_IDS) {
    if (seeded.has(id)) continue;
    const builtin = builtins.find((skill) => skill.artifact.id === id);
    if (!builtin) continue;
    // A skill already installed under this id (a custom one, or one an admin installed) stays as it is.
    if (existsSync(join(skillsDir, id, "skill.json")) || options.uninstalledBefore?.(id)) {
      seeded.add(id);
      continue;
    }
    // Never at the cost of a skill the admin installed: the default goes in only if every installed skill still fits.
    const current = buildMindStoneSkillsPrompt(skillsDir, { loadOnDemand: options.loadOnDemand === true });
    const block = options.loadOnDemand === true
      ? renderMindStoneSkillCatalogEntry(builtin.artifact)
      : renderMindStoneSkillForPrompt(builtin.artifact, builtin.skillMarkdown ?? "");
    if (current.listedOnly.length > 0 || current.used + block.length > current.budget) {
      skipped.push({ id, reason: "over_budget" });
      continue;
    }
    writeInstalledMindStoneSkill(skillsDir, builtin.artifact, builtin.skillMarkdown ?? "");
    installed.push(id);
    seeded.add(id);
  }
  // Every other built-in, off by default (#462). Never over anything already under the id: an upgrade keeps
  // each skill exactly as it was.
  const offIds = builtins
    .map((skill) => skill.artifact.id)
    .filter((id) => !DEFAULT_SKILL_IDS.includes(id) && !seeded.has(id))
    .filter((id) => {
      if (existsSync(join(skillsDir, id)) || options.uninstalledBefore?.(id)) {
        seeded.add(id);
        return false;
      }
      return true;
    });
  if (offIds.length > 0) {
    // The entries first, then the folders: a stop part-way leaves a skill off, never on. A list that can't be
    // trusted is never rewritten; nothing is installed and a later start tries again.
    const listed = setMindStoneSkillsOffByDefault(skillsDir, offIds);
    if (listed.ok) {
      for (const id of offIds) {
        const builtin = builtins.find((skill) => skill.artifact.id === id)!;
        writeInstalledMindStoneSkill(skillsDir, builtin.artifact, builtin.skillMarkdown ?? "", { offByDefault: true });
        installedOff.push(id);
        seeded.add(id);
        remember();
      }
    }
  }
  remember();
  return { installed, installedOff, seeded: [...seeded].sort(), skipped };
}

/** The policy marker (#462): `<skillsDir>/defaults-policy.json`. */
export const SKILL_DEFAULTS_POLICY_FILE = "defaults-policy.json";

export type SkillDefaultsPolicy = {
  /** "qa-only": only qa on by default. */
  policy: "qa-only";
  /** When this install first started with the rule. */
  at: string;
  /**
   * The install existed before this rule (it had skills, or seeded defaults or personas, at that first start). Such
   * an install is never given back a built-in that an earlier release installed by default and that is gone now
   * (PRE_462_DEFAULT_SKILL_IDS): its absence means an Admin removed it.
   */
  upgradedInstall: boolean;
  /** The built-ins other than qa that were on then (an install upgraded from an earlier default); empty on a fresh install. */
  builtinsOnBefore: string[];
};

/** The marker, or undefined when there is none or it can't be read. */
export function readSkillDefaultsPolicy(skillsDir: string): SkillDefaultsPolicy | undefined {
  try {
    const parsed = JSON.parse(readFileSync(join(skillsDir, SKILL_DEFAULTS_POLICY_FILE), "utf8")) as Partial<SkillDefaultsPolicy>;
    if (parsed.policy !== "qa-only" || typeof parsed.at !== "string" || !Array.isArray(parsed.builtinsOnBefore)) return undefined;
    const builtinsOnBefore = parsed.builtinsOnBefore.filter((id): id is string => typeof id === "string" && !validateSkillId(id));
    // A marker without the field (written before it existed) counts as an upgrade when it saw built-ins on.
    const upgradedInstall = typeof parsed.upgradedInstall === "boolean" ? parsed.upgradedInstall : builtinsOnBefore.length > 0;
    return { policy: "qa-only", at: parsed.at, upgradedInstall, builtinsOnBefore };
  } catch {
    return undefined;
  }
}

/**
 * The built-ins other than `qa` that are on here now (#462): installed as a built-in (origin "builtin"), loading,
 * not disabled and not off by default. A list of disabled skills that can't be read means none is on (every
 * installed skill is out, fail closed).
 */
export function builtinSkillsOnNow(skillsDir: string, options: { strict?: boolean } = {}): string[] {
  const disabled = readDisabledMindStoneSkills(skillsDir);
  // Strict (the marker): a list that can't be read is not "none on", so nothing is recorded and a later start tries again.
  if (!disabled.ok) {
    if (options.strict) throw new Error(`the list of disabled skills can't be read: ${disabled.error.split(":")[0]}`);
    return [];
  }
  const builtinIds = new Set(builtinMindStoneSkills().map((skill) => skill.artifact.id));
  let installed: string[];
  try {
    installed = discoverMindStoneSkills(skillsDir).filter((skill) => skill.source === "installed" && !skill.error).map((skill) => skill.id);
  } catch (error) {
    if (options.strict) throw error;
    return [];
  }
  return installed
    .filter((id) => builtinIds.has(id) && !DEFAULT_SKILL_IDS.includes(id) && !disabled.ids.has(id) && !disabled.offByDefault.has(id))
    .filter((id) => {
      const loaded = loadMindStoneSkillArtifact(skillsDir, id, "installed");
      return loaded.ok && loaded.skill.artifact.origin === "builtin";
    })
    .sort();
}

/**
 * The built-in skills the releases before #462 installed by default (0.3.11 and earlier: `qa`, and the thirteen skills
 * of the four built-in personas, installed with them). On an install from before #462, one of these that isn't there
 * was removed by an Admin (with the admin API, the CLI, or by hand; the CLI of those releases wrote no audit line), so
 * it is never installed again, and a persona that lists it doesn't bring it back.
 *
 * This list is fixed: it is what those releases installed, and it doesn't grow. A built-in added in a later release is
 * not on it, so every install, an upgraded one included, gets that skill installed once, off by default.
 */
export const PRE_462_DEFAULT_SKILL_IDS: readonly string[] = Object.freeze([
  "qa",
  "market-research",
  "proposal-writer",
  "deck-review",
  "deck-builder",
  "email-triage",
  "calendar-help",
  "meeting-notes",
  "deliverable-tracker",
  "assessment-plan",
  "findings-writeup",
  "exec-summary",
  "control-mapping",
  "policy-gap-review",
]);

/** Whether this skills folder (and personas folder) holds an install made before #462's marker: anything seeded or installed. */
function installLayoutExists(skillsDir: string, personasDir?: string): boolean {
  if (existsSync(seededFile(skillsDir))) return true;
  if (personasDir && existsSync(join(personasDir, "defaults-seeded.json"))) return true;
  try {
    return discoverMindStoneSkills(skillsDir).some((skill) => skill.source === "installed");
  } catch {
    // A folder that can't be read: not known to be fresh, so treated as an install that predates the rule.
    return existsSync(skillsDir);
  }
}

/**
 * Whether this install predates #462's off-by-default rule: the marker says so, or, with no marker yet (its first start
 * with the rule, or a marker that couldn't be written), an install layout is already there.
 */
export function installPredatesSkillDefaults(skillsDir: string, personasDir?: string): boolean {
  const marker = readSkillDefaultsPolicy(skillsDir);
  return marker ? marker.upgradedInstall : installLayoutExists(skillsDir, personasDir);
}

/**
 * A built-in this start must not install (#462): on an install that predates the rule, one that the earlier releases
 * installed by default and that is gone now. Combine it with the audit log's uninstalls as `uninstalledBefore`.
 */
export function builtinRemovedBefore462(skillsDir: string, personasDir?: string): (id: string) => boolean {
  const predates = installPredatesSkillDefaults(skillsDir, personasDir);
  return (id) => predates && PRE_462_DEFAULT_SKILL_IDS.includes(id);
}

/**
 * Writes the policy marker the first time a release with the rule starts here (#462), before any seeding: whether the
 * install predates the rule, and which built-ins other than qa are on now (never the ones off by default). Never
 * rewritten once there. Throws when the list of disabled skills or the skills folder can't be read, or the marker
 * can't be written: nothing is recorded, and the next start tries again.
 */
export function recordSkillDefaultsPolicy(skillsDir: string, options: { personasDir?: string; now?: Date } = {}): { created: boolean; policy: SkillDefaultsPolicy } {
  const existing = readSkillDefaultsPolicy(skillsDir);
  if (existing) return { created: false, policy: existing };
  const now = options.now ?? new Date();
  const policy: SkillDefaultsPolicy = {
    policy: "qa-only",
    at: now.toISOString(),
    upgradedInstall: installLayoutExists(skillsDir, options.personasDir),
    builtinsOnBefore: builtinSkillsOnNow(skillsDir, { strict: true }),
  };
  mkdirSync(skillsDir, { recursive: true });
  const target = join(skillsDir, SKILL_DEFAULTS_POLICY_FILE);
  const temp = `${target}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, `${JSON.stringify(policy, null, 2)}\n`, { mode: 0o600 });
  renameSync(temp, target);
  return { created: true, policy };
}
