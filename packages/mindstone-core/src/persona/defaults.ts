/**
 * Built-in personas, seeded once and inactive. Each lives in the repository at
 * `packages/mindstone-core/assets/personas/<id>/` (PERSONA.md, metadata.json, skills.json, and safety.md where it has
 * one) and is copied into the install's personas folder the first time the gateway starts with it, the way the default
 * skills are (skills/defaults.ts):
 *
 * - **Once.** Each id seeded is remembered in `<personasDir>/defaults-seeded.json`, so an admin who deletes a seeded
 *   persona keeps it deleted, and an edited one is never overwritten.
 * - **Never over anything.** A persona already in the folder under that id (any persona, the admin's or an older
 *   copy) is left as it is and counted as seeded. So is an id the config already names (an active persona, a route's,
 *   a workflow step's): a persona appearing under it would be active without anyone switching to it.
 * - **Inactive.** Seeding only writes the folder; nothing in the config changes. The Personas page shows it as
 *   available.
 * - **With its skills, off.** A persona's skills.json limits the turn to those skills while it's active, so a persona
 *   whose list points at skills that aren't installed would leave the agent with none of them. Seeding installs each
 *   listed skill off by default (#462: built-ins only, a seeded persona can't bring a skill of its own), so it is on
 *   only while that persona answers (or after an Admin turns it on), never because the persona was added. The gateway
 *   seeds every built-in skill this way before the personas, so this is only a fallback. A listed skill that isn't
 *   installed already is installed, unless the
 *   admin uninstalled it before (the audit log says so, or it is a default skill seeded once and gone since); the
 *   persona is then added without that skill on its list (unless every skill it lists was removed: an empty list
 *   would mean every skill, so it keeps its list, naming skills that aren't installed). A folder already in the skills
 *   folder under a listed id is left as it is, and the persona lists it all the same. If one wouldn't fit in the skills prompt budget, or a listed skill isn't a built-in,
 *   the persona isn't seeded this time and isn't remembered, so a later start tries again.
 *
 * The built-in personas are found by listing the assets folder, so adding a persona is adding a folder there.
 */
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { randomBytes } from "node:crypto";
import { builtinMindStoneSkills, writeInstalledMindStoneSkill } from "../skills/artifacts.js";
import { readSeededDefaultSkills } from "../skills/defaults.js";
import { setMindStoneSkillsOffByDefault } from "../skills/disabled.js";
import { buildMindStoneSkillsPrompt, renderMindStoneSkillCatalogEntry, renderMindStoneSkillForPrompt } from "../skills/prompt.js";
import { PERSONA_PROPOSAL_ID } from "./create.js";
import { loadMindStonePersona } from "./load.js";

/** The files a built-in persona may have; nothing else in its assets folder is copied. */
export const BUILTIN_PERSONA_FILES: readonly string[] = ["PERSONA.md", "metadata.json", "safety.md", "skills.json", "workflows.json", "knowledgebases.json"];

/** Where the built-in personas are in this build: `packages/mindstone-core/assets/personas`. */
export function builtinPersonasDir(): string {
  // dist/persona/defaults.js (and src/persona/defaults.ts) are two levels under the package folder.
  return resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "assets", "personas");
}

/** The built-in personas' ids: each folder in the assets folder holding a PERSONA.md, in name order. */
export function builtinPersonaIds(dir: string = builtinPersonasDir()): string[] {
  if (!existsSync(dir)) return [];
  return readdirSync(dir, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && PERSONA_PROPOSAL_ID.test(entry.name) && existsSync(join(dir, entry.name, "PERSONA.md")))
    .map((entry) => entry.name)
    .sort();
}

function seededFile(personasDir: string): string {
  return join(personasDir, "defaults-seeded.json");
}

/** The built-in personas already seeded here (copied once, whatever became of them since). */
export function readSeededDefaultPersonas(personasDir: string): string[] {
  try {
    const parsed = JSON.parse(readFileSync(seededFile(personasDir), "utf8")) as { seeded?: unknown };
    return Array.isArray(parsed.seeded) ? parsed.seeded.filter((id): id is string => typeof id === "string") : [];
  } catch {
    return [];
  }
}

export type SeedDefaultPersonasOptions = {
  /** The install's skills folder: where a persona's listed built-in skills are installed. */
  skillsDir: string;
  /** Ids the config names (referencedPersonaIds): never seeded, since a folder there would be active at once. */
  referencedPersonaIds?: ReadonlySet<string>;
  /** True when this skill was uninstalled here before (the admin audit log): it is not installed again. */
  uninstalledBefore?: (skillId: string) => boolean;
  /** The install's turns load skills on demand: the budget is the catalog's. Absent: the full form. */
  loadOnDemand?: boolean;
  /** The built-in personas' folder; the build's own by default (a test gives its own). */
  builtinDir?: string;
};

export type SeedDefaultPersonasResult = {
  /** Personas copied in now. */
  installed: string[];
  /** Built-in skills installed now, for those personas. */
  skillsInstalled: string[];
  seeded: string[];
  /** Personas left out this time, with why; not remembered, so a later start tries again. */
  skipped: { id: string; reason: "over_budget" | "not_builtin_skill" | "invalid"; detail?: string }[];
};

/** Copies each built-in persona not seeded before, inactive, with its built-in skills. Never replaces anything. */
export function seedDefaultMindStonePersonas(personasDir: string, options: SeedDefaultPersonasOptions): SeedDefaultPersonasResult {
  const builtinDir = options.builtinDir ?? builtinPersonasDir();
  const before = readSeededDefaultPersonas(personasDir);
  const seeded = new Set(before);
  const installed: string[] = [];
  const skillsInstalled: string[] = [];
  const skipped: SeedDefaultPersonasResult["skipped"] = [];
  const builtinSkills = builtinMindStoneSkills();
  const referenced = new Set([...(options.referencedPersonaIds ?? [])].map((id) => id.toLowerCase()));
  const existing = new Set(existsSync(personasDir) ? readdirSync(personasDir).map((name) => name.toLowerCase()) : []);
  for (const id of builtinPersonaIds(builtinDir)) {
    if (seeded.has(id)) continue;
    // A persona already here under this id stays as it is; an id the config names is never filled in.
    if (existing.has(id.toLowerCase()) || referenced.has(id.toLowerCase())) {
      seeded.add(id);
      continue;
    }
    const loaded = loadMindStonePersona(builtinDir, id);
    if (!loaded.ok) {
      skipped.push({ id, reason: "invalid", detail: loaded.error });
      continue;
    }
    // Its skills: built-ins only, each installed unless it is already, or the admin uninstalled it before.
    const wanted = loaded.persona.skills.map((skillId) => ({ skillId, builtin: builtinSkills.find((skill) => skill.artifact.id === skillId) }));
    const notBuiltin = wanted.filter((entry) => !entry.builtin).map((entry) => entry.skillId);
    if (notBuiltin.length > 0) {
      skipped.push({ id, reason: "not_builtin_skill", detail: notBuiltin.join(", ") });
      continue;
    }
    // A default skill seeded once and not there now (qa) was removed by an admin: it isn't installed again either.
    const seededSkills = new Set(readSeededDefaultSkills(options.skillsDir));
    // Removed before: the persona is still added, without it on its list (a list naming a skill that isn't installed
    // would be refused when the persona is next edited).
    const removed = new Set(
      wanted
        .filter((entry) => !existsSync(join(options.skillsDir, entry.skillId)) && (seededSkills.has(entry.skillId) || options.uninstalledBefore?.(entry.skillId)))
        .map((entry) => entry.skillId),
    );
    // Anything already in the skills folder under the id (an installed skill, or a folder an admin made) is left as it is.
    const toInstall = wanted.filter((entry) => !existsSync(join(options.skillsDir, entry.skillId)) && !removed.has(entry.skillId));
    // Never at the cost of a skill already installed, in the form measured (the gateway's turns'): all of them go in
    // only if every installed skill still fits. Another form (mindstone chat's full text) can still overflow.
    if (toInstall.length > 0) {
      const current = buildMindStoneSkillsPrompt(options.skillsDir, { loadOnDemand: options.loadOnDemand === true });
      const added = toInstall.reduce((sum, entry) => {
        const artifact = entry.builtin!.artifact;
        const block = options.loadOnDemand === true ? renderMindStoneSkillCatalogEntry(artifact) : renderMindStoneSkillForPrompt(artifact, entry.builtin!.skillMarkdown ?? "");
        return sum + block.length;
      }, 0);
      if (current.listedOnly.length > 0 || current.used + added > current.budget) {
        skipped.push({ id, reason: "over_budget" });
        continue;
      }
    }
    // Skills first: if the copy below fails, the next start finds them installed and adds the persona then.
    // Off by default (#462): the entries first, then the folders, so a stop part-way leaves a skill off, never on.
    if (toInstall.length > 0) {
      const listed = setMindStoneSkillsOffByDefault(options.skillsDir, toInstall.map((entry) => entry.skillId));
      if (!listed.ok) {
        skipped.push({ id, reason: "invalid", detail: listed.error });
        continue;
      }
    }
    for (const entry of toInstall) {
      writeInstalledMindStoneSkill(options.skillsDir, entry.builtin!.artifact, entry.builtin!.skillMarkdown ?? "", { offByDefault: true });
      skillsInstalled.push(entry.skillId);
    }
    // An empty list would mean every skill: with all of them removed, the persona keeps its list (the runtime reports
    // the missing skills; nothing more is loaded).
    const kept = loaded.persona.skills.filter((skillId) => !removed.has(skillId));
    copyBuiltinPersona(builtinDir, id, personasDir, removed.size > 0 && kept.length > 0 ? kept : undefined);
    installed.push(id);
    seeded.add(id);
  }
  if (seeded.size !== before.length) {
    mkdirSync(personasDir, { recursive: true });
    const temp = `${seededFile(personasDir)}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
    writeFileSync(temp, `${JSON.stringify({ seeded: [...seeded].sort() }, null, 2)}\n`, { mode: 0o600 });
    renameSync(temp, seededFile(personasDir));
  }
  return { installed, skillsInstalled, seeded: [...seeded].sort(), skipped };
}

/** Copies one built-in persona's known files: staged beside the target, then moved in one rename, never over a folder. */
function copyBuiltinPersona(builtinDir: string, id: string, personasDir: string, skills?: string[]): void {
  mkdirSync(personasDir, { recursive: true });
  // The staging folder starts with a dot, which persona discovery skips.
  const staging = mkdtempSync(join(personasDir, ".staging-"));
  try {
    for (const file of BUILTIN_PERSONA_FILES) {
      const from = join(builtinDir, id, file);
      if (existsSync(from)) copyFileSync(from, join(staging, file));
    }
    if (skills) writeFileSync(join(staging, "skills.json"), `${JSON.stringify(skills)}\n`);
    // Exclusive: a folder that appeared since the check wins, and nothing is copied over it.
    const target = join(personasDir, id);
    mkdirSync(target);
    try {
      renameSync(staging, target);
    } catch (error) {
      // The empty folder just made would block this persona for good: take it away again.
      try {
        rmdirSync(target);
      } catch {
        // Not empty, or gone: leave it.
      }
      throw error;
    }
  } finally {
    rmSync(staging, { recursive: true, force: true });
  }
}
