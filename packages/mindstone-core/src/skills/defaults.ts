/**
 * Skills installed by default (#342 item 4, #462). Every built-in skill is installed once; only `qa` is on
 * (#462: QA is the one built-in on by default). The others are installed off by default
 * (disabled.json's `offByDefault`): out of every turn until an Admin turns one on with Turn on, or a persona or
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
import { builtinPersonaIds, builtinPersonasDir } from "../persona/defaults.js";
import { loadMindStonePersona } from "../persona/load.js";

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
   * The install existed before this rule (it had skills, or seeded defaults or personas, at that first start). A
   * record for diagnosis only: what counts as removed is decided on evidence (builtinRemovedBefore462), not on this.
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
 * The built-in skills the releases before #462 installed by default (0.3.1 to 0.3.11: `qa`, and the thirteen skills of
 * the four built-in personas, installed with them). One of these that is missing from a skills folder those releases
 * seeded was removed by an Admin (with the admin API, the CLI, or by hand; the CLI of those releases wrote no audit
 * line), so it is never installed again, and a persona that lists it doesn't bring it back. builtinRemovedBefore462
 * decides that on evidence it was installed in this folder.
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

/** Reasons default seeding has written on its `skill_installed` lines, from 0.3.1 through this release. */
const SEEDING_REASONS = new Set(["default_skill", "default_persona", "default_skill_off"]);

/**
 * What the admin audit log says about installs here (`skill_installed` lines only): the ids it records as installed,
 * whatever the reason, and whether it holds a seeding line (reason default_skill, default_persona or
 * default_skill_off). A log with no seeding line (deleted, emptied or rotated since 0.3.x seeded this folder) can't
 * show what is absent, but the install lines it holds still count. Undefined when the log can't be read (missing
 * included). Only asked for a folder with its own defaults-seeded.json, which 0.3.1 to 0.3.11 never wrote without
 * auditing the seeding.
 */
function auditInstalledSkills(dataDir: string): { installed: Set<string>; seeding: boolean } | undefined {
  let text: string;
  try {
    text = readFileSync(join(dataDir, "admin", "audit.jsonl"), "utf8");
  } catch {
    return undefined;
  }
  const ids = new Set<string>();
  let seedingLines = 0;
  for (const line of text.split("\n")) {
    // Only lines that name a skill are parsed; the action decides what counts.
    if (!line.includes('"skill"')) continue;
    try {
      const event = JSON.parse(line) as { action?: unknown; skill?: unknown; reason?: unknown };
      if (event.action !== "skill_installed" || typeof event.skill !== "string") continue;
      ids.add(event.skill);
      if (typeof event.reason === "string" && SEEDING_REASONS.has(event.reason)) seedingLines += 1;
    } catch {
      // A line cut short: the rest still count.
    }
  }
  return { installed: ids, seeding: seedingLines > 0 };
}

/** The skills the seeded built-in personas list (the personas folder's defaults-seeded.json, their shipped lists). */
function seededPersonaSkills(personasDir: string | undefined): Set<string> {
  const ids = new Set<string>();
  if (!personasDir) return ids;
  let seeded: unknown[] = [];
  try {
    const parsed = JSON.parse(readFileSync(join(personasDir, "defaults-seeded.json"), "utf8")) as { seeded?: unknown };
    seeded = Array.isArray(parsed.seeded) ? parsed.seeded : [];
  } catch {
    return ids;
  }
  const builtinDir = builtinPersonasDir();
  for (const personaId of seeded) {
    if (typeof personaId !== "string" || !builtinPersonaIds(builtinDir).includes(personaId)) continue;
    const loaded = loadMindStonePersona(builtinDir, personaId);
    if (loaded.ok) for (const skillId of loaded.persona.skills) ids.add(skillId);
  }
  return ids;
}

/**
 * A built-in this start must not install (#462): a default of the earlier releases (PRE_462_DEFAULT_SKILL_IDS) that is
 * missing here, with evidence it was installed in THIS skills folder, so an Admin removed it. Evidence is one of:
 * 1. this folder's defaults-seeded.json lists it (`qa`);
 * 2. this folder has its own defaults-seeded.json (earlier seeding ran against it) and the admin audit log records it
 *    installed (`skill_installed`: 0.3.1 to 0.3.11 wrote `reason: "default_skill"` and `"default_persona"`, and the
 *    admin API and the CLI write the same action);
 * 3. as well, when the audit log is missing, unreadable, or holds no seeding line: this folder has its own
 *    defaults-seeded.json and a seeded built-in persona lists it. The personas' lists are added to the log's install
 *    lines, never put in their place.
 * A folder without its own defaults-seeded.json was never seeded (a release before 0.3.1, or a new folder the config
 * points at): nothing in it counts as removed, as 0.3.11 would have seen it. Combine with the audit log's uninstalls
 * as `uninstalledBefore`.
 *
 * Known residuals: when the config moved to a new skills folder and that folder was later seeded too, install lines the
 * audit log holds from the old folder still count for the new one; and a log an Admin cut down by hand that still holds
 * some seeding lines is believed as it is.
 */
export function builtinRemovedBefore462(skillsDir: string, options: { personasDir?: string; dataDir?: string } = {}): (id: string) => boolean {
  const ownSeeded = existsSync(seededFile(skillsDir));
  if (!ownSeeded) return () => false;
  const listed = new Set(readSeededDefaultSkills(skillsDir));
  // With no data dir there is no audit evidence and no fallback.
  const audit = options.dataDir ? auditInstalledSkills(options.dataDir) : { installed: new Set<string>(), seeding: true };
  // A log that is missing, unreadable or holds no seeding line can't show what is absent: the seeded personas' lists
  // are added to whatever install lines it holds.
  const byPersona = audit === undefined || !audit.seeding ? seededPersonaSkills(options.personasDir) : new Set<string>();
  return (id) => PRE_462_DEFAULT_SKILL_IDS.includes(id) && (listed.has(id) || audit?.installed.has(id) === true || byPersona.has(id));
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
