import { existsSync, lstatSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { validateSkillId } from "./artifacts.js";

/**
 * Disabled skills (#287): installed skills an admin has switched off. A
 * disabled skill stays installed (its folder, its files, its place in the
 * list) but is out of the owner's prompt, and out of every persona and
 * workflow skill list, from the next turn.
 *
 * The list lives in the skills directory, `<skillsDir>/disabled.json`, not in
 * the config: every reader of the skills directory (the gateway, core chat,
 * the Pi adapter, doctor, the CLI) sees it without being handed the config,
 * and a config patch can't take a skill off it. Taking one off it (enabling)
 * puts the skill back into the prompt, so it goes through the admin API's
 * enable route, which needs the advanced-settings permission, as installing
 * does. `disabled.json` is not a skill id (it has a dot), so it can never be
 * taken for a skill folder.
 */
export const DISABLED_SKILLS_FILE = "disabled.json";

export type DisabledSkills =
  | { ok: true; ids: Set<string> }
  /** The file is there but can't be read, isn't the expected JSON, or is a link: every installed skill counts as disabled (fail closed). */
  | { ok: false; error: string };

/**
 * The disabled ids. No file is an empty list. A file that can't be trusted
 * fails closed: a broken list must never bring a disabled skill back into the
 * prompt, so the caller treats every installed skill as disabled until it is
 * fixed on the host.
 */
export function readDisabledMindStoneSkills(skillsDir: string): DisabledSkills {
  const path = join(skillsDir, DISABLED_SKILLS_FILE);
  try {
    if (!existsSync(path)) {
      // A dangling link is "not there" to existsSync, and is still not a list.
      try {
        if (lstatSync(path).isSymbolicLink()) return { ok: false, error: `${DISABLED_SKILLS_FILE} is a link` };
      } catch {
        // Nothing there at all.
      }
      return { ok: true, ids: new Set() };
    }
    const stat = lstatSync(path);
    if (stat.isSymbolicLink()) return { ok: false, error: `${DISABLED_SKILLS_FILE} is a link` };
    if (!stat.isFile()) return { ok: false, error: `${DISABLED_SKILLS_FILE} is not a file` };
    const parsed: unknown = JSON.parse(readFileSync(path, "utf-8"));
    const list = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as { disabled?: unknown }).disabled : undefined;
    if (!Array.isArray(list) || !list.every((id) => typeof id === "string")) {
      return { ok: false, error: `${DISABLED_SKILLS_FILE} must be {"disabled": [skill ids]}` };
    }
    return { ok: true, ids: new Set((list as string[]).filter((id) => !validateSkillId(id))) };
  } catch (error) {
    return { ok: false, error: `${DISABLED_SKILLS_FILE} can't be read: ${error instanceof Error ? error.message : String(error)}` };
  }
}

/** Written whole to a temporary file, then renamed over the list: a failure part-way leaves the old list. */
function writeDisabledList(skillsDir: string, ids: Set<string>): void {
  const path = join(skillsDir, DISABLED_SKILLS_FILE);
  const temp = join(skillsDir, `.${DISABLED_SKILLS_FILE}.tmp`);
  try {
    writeFileSync(temp, `${JSON.stringify({ disabled: [...ids].sort() }, null, 2)}\n`);
    renameSync(temp, path);
  } finally {
    rmSync(temp, { force: true });
  }
}

/** A real folder named exactly `id` (case included) directly in the skills directory, holding a skill.json. */
export function isInstalledSkillFolder(skillsDir: string, id: string): boolean {
  if (validateSkillId(id)) return false;
  try {
    if (!readdirSync(skillsDir).includes(id)) return false;
    const stat = lstatSync(join(skillsDir, id));
    return stat.isDirectory() && existsSync(join(skillsDir, id, "skill.json"));
  } catch {
    return false;
  }
}

export type SetSkillDisabledResult =
  | { ok: true; skillId: string; disabled: boolean; changed: boolean }
  | { ok: false; code: "not_found" | "list_unreadable"; error: string };

/**
 * Disable or enable one installed skill. The caller holds its write lock and
 * checks permissions: enabling needs the advanced-settings permission,
 * disabling does not. Not installed is `not_found`; a list that can't be
 * trusted is never rewritten (`list_unreadable`): rewriting it would bring
 * back every skill it held. Doing what is already so is not an error.
 */
export function setMindStoneSkillDisabled(skillsDir: string, skillId: string, disabled: boolean): SetSkillDisabledResult {
  if (!isInstalledSkillFolder(skillsDir, skillId)) return { ok: false, code: "not_found", error: `no installed skill named "${skillId}"` };
  const current = readDisabledMindStoneSkills(skillsDir);
  if (!current.ok) {
    return { ok: false, code: "list_unreadable", error: `the list of disabled skills can't be read (${current.error.split(":")[0]}); fix or remove ${DISABLED_SKILLS_FILE} in the skills directory on the gateway host` };
  }
  if (current.ids.has(skillId) === disabled) return { ok: true, skillId, disabled, changed: false };
  if (disabled) current.ids.add(skillId);
  else current.ids.delete(skillId);
  writeDisabledList(skillsDir, current.ids);
  return { ok: true, skillId, disabled, changed: true };
}

/**
 * Drop an id from the list without asking whether it is installed: after an
 * uninstall, and before a fresh install, so a skill installed later under the
 * same id doesn't arrive disabled by an old entry. A list that can't be
 * trusted is left as it is. Best effort: a list that can't be written never
 * fails the uninstall or install around it; the entry stays, which can only
 * keep a skill of that id out of the prompt (it is listed as disabled).
 */
export function forgetDisabledMindStoneSkill(skillsDir: string, skillId: string): void {
  const current = readDisabledMindStoneSkills(skillsDir);
  if (!current.ok || !current.ids.has(skillId)) return;
  current.ids.delete(skillId);
  try {
    writeDisabledList(skillsDir, current.ids);
  } catch {
    // Left as it was: see above.
  }
}
