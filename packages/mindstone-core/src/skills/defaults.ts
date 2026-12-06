/**
 * Skills installed by default (#342 item 4): the built-in `qa` skill, so review and verification guidance is in the
 * owner's prompt on every install (Clint: QA is mandatory).
 *
 * Each default is installed once and remembered in `<skillsDir>/defaults-seeded.json`: an admin who uninstalls it
 * later keeps it uninstalled, a disabled one stays disabled (the disabled list is separate), and a custom skill
 * already installed under the same id is left alone (and counted as seeded, so it is never replaced). A default the
 * caller says was uninstalled before (the admin audit log, on an install from before this file) counts as seeded too.
 *
 * A default that would push an installed skill out of the skills prompt budget (or skills already over it) is skipped
 * and not remembered, so a later start tries again. The budget is measured in the form the install's turns use
 * (`loadOnDemand`, #342 item 5): with skills on demand a default takes one catalog line, not its full text.
 */
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { builtinMindStoneSkills, writeInstalledMindStoneSkill } from "./artifacts.js";
import { buildMindStoneSkillsPrompt, renderMindStoneSkillCatalogEntry, renderMindStoneSkillForPrompt } from "./prompt.js";

/** The built-in skills every install starts with. */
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
  installed: string[];
  seeded: string[];
  /** Defaults left out this time, with why; not remembered, so a later start tries again. */
  skipped: { id: string; reason: "over_budget" }[];
};

/** Installs each default not seeded before; returns the ids installed now. Never replaces an installed skill. */
export function seedDefaultMindStoneSkills(skillsDir: string, options: SeedDefaultSkillsOptions = {}): SeedDefaultSkillsResult {
  const before = readSeededDefaultSkills(skillsDir);
  const seeded = new Set(before);
  const installed: string[] = [];
  const skipped: SeedDefaultSkillsResult["skipped"] = [];
  const builtins = builtinMindStoneSkills();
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
  if (seeded.size !== before.length) {
    mkdirSync(skillsDir, { recursive: true });
    const temp = `${seededFile(skillsDir)}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
    writeFileSync(temp, `${JSON.stringify({ seeded: [...seeded].sort() }, null, 2)}\n`, { mode: 0o600 });
    renameSync(temp, seededFile(skillsDir));
  }
  return { installed, seeded: [...seeded].sort(), skipped };
}
