/**
 * Skills installed by default (#342 item 4): the built-in `qa` skill, so review and verification guidance is in the
 * owner's prompt on every install (Clint: QA is mandatory).
 *
 * Each default is installed once and remembered in `<skillsDir>/defaults-seeded.json`: an admin who uninstalls it
 * later keeps it uninstalled, a disabled one stays disabled (the disabled list is separate), and a custom skill
 * already installed under the same id is left alone (and counted as seeded, so it is never replaced).
 */
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { builtinMindStoneSkills, writeInstalledMindStoneSkill } from "./artifacts.js";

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

/** Installs each default not seeded before; returns the ids installed now. Never replaces an installed skill. */
export function seedDefaultMindStoneSkills(skillsDir: string): { installed: string[]; seeded: string[] } {
  const seeded = new Set(readSeededDefaultSkills(skillsDir));
  const installed: string[] = [];
  const builtins = builtinMindStoneSkills();
  for (const id of DEFAULT_SKILL_IDS) {
    if (seeded.has(id)) continue;
    const builtin = builtins.find((skill) => skill.artifact.id === id);
    if (!builtin) continue;
    // A skill already installed under this id (a custom one, or one an admin installed) stays as it is.
    if (!existsSync(join(skillsDir, id, "skill.json"))) {
      writeInstalledMindStoneSkill(skillsDir, builtin.artifact, builtin.skillMarkdown ?? "");
      installed.push(id);
    }
    seeded.add(id);
  }
  if (installed.length > 0 || seeded.size !== readSeededDefaultSkills(skillsDir).length) {
    mkdirSync(skillsDir, { recursive: true });
    const temp = `${seededFile(skillsDir)}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
    writeFileSync(temp, `${JSON.stringify({ seeded: [...seeded].sort() }, null, 2)}\n`, { mode: 0o600 });
    renameSync(temp, seededFile(skillsDir));
  }
  return { installed, seeded: [...seeded].sort() };
}
