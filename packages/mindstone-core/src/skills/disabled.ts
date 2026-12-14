import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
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

/**
 * Off by default (#462): built-in skills installed but not turned on. The same file carries them, as
 * `{"disabled": [...], "offByDefault": [...]}`, so one write changes both and every reader sees both. An
 * off-by-default skill is out of a turn unless the turn's skill list (the active persona's, or a workflow
 * step's) names it: a persona brings its skills on while it answers. An admin's Disable wins over that.
 * Enabling a skill takes it off both lists. A file without `offByDefault` (every install before #462) has
 * none, so an upgrade turns nothing off.
 */
export type DisabledSkills =
  | { ok: true; ids: Set<string>; offByDefault: Set<string> }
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
      return { ok: true, ids: new Set(), offByDefault: new Set() };
    }
    const stat = lstatSync(path);
    if (stat.isSymbolicLink()) return { ok: false, error: `${DISABLED_SKILLS_FILE} is a link` };
    if (!stat.isFile()) return { ok: false, error: `${DISABLED_SKILLS_FILE} is not a file` };
    const parsed: unknown = JSON.parse(readFileSync(path, "utf-8"));
    const object = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as { disabled?: unknown; offByDefault?: unknown }) : undefined;
    const list = object?.disabled;
    const off = object?.offByDefault ?? [];
    if (!Array.isArray(list) || !list.every((id) => typeof id === "string") || !Array.isArray(off) || !off.every((id) => typeof id === "string")) {
      return { ok: false, error: `${DISABLED_SKILLS_FILE} must be {"disabled": [skill ids], "offByDefault": [skill ids]}` };
    }
    const valid = (ids: string[]) => new Set(ids.filter((id) => !validateSkillId(id)));
    return { ok: true, ids: valid(list as string[]), offByDefault: valid(off as string[]) };
  } catch (error) {
    return { ok: false, error: `${DISABLED_SKILLS_FILE} can't be read: ${error instanceof Error ? error.message : String(error)}` };
  }
}

/** Written whole to a temporary file, then renamed over the list: a failure part-way leaves the old list. */
function writeDisabledList(skillsDir: string, ids: Set<string>, offByDefault: Set<string>): void {
  const path = join(skillsDir, DISABLED_SKILLS_FILE);
  const temp = join(skillsDir, `.${DISABLED_SKILLS_FILE}.tmp`);
  try {
    mkdirSync(skillsDir, { recursive: true });
    // offByDefault is written only when it holds something: a list an older gateway wrote reads the same.
    writeFileSync(temp, `${JSON.stringify({ disabled: [...ids].sort(), ...(offByDefault.size ? { offByDefault: [...offByDefault].sort() } : {}) }, null, 2)}\n`);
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
 * Enabling turns a skill on (#462): it leaves both the disabled list and the
 * off-by-default list. Disabling leaves an off-by-default entry as it is
 * (Disable wins over it, and Enable clears both).
 */
export function setMindStoneSkillDisabled(skillsDir: string, skillId: string, disabled: boolean): SetSkillDisabledResult {
  if (!isInstalledSkillFolder(skillsDir, skillId)) return { ok: false, code: "not_found", error: `no installed skill named "${skillId}"` };
  const current = readDisabledMindStoneSkills(skillsDir);
  if (!current.ok) {
    return { ok: false, code: "list_unreadable", error: `the list of disabled skills can't be read (${current.error.split(":")[0]}); fix or remove ${DISABLED_SKILLS_FILE} in the skills directory on the gateway host` };
  }
  const offBefore = current.offByDefault.has(skillId);
  if (current.ids.has(skillId) === disabled && (disabled || !offBefore)) return { ok: true, skillId, disabled, changed: false };
  if (disabled) current.ids.add(skillId);
  else {
    current.ids.delete(skillId);
    current.offByDefault.delete(skillId);
  }
  writeDisabledList(skillsDir, current.ids, current.offByDefault);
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
export function forgetDisabledMindStoneSkill(skillsDir: string, skillId: string, options: { keepOffByDefault?: boolean } = {}): void {
  const current = readDisabledMindStoneSkills(skillsDir);
  const forgetOff = !options.keepOffByDefault && current.ok && current.offByDefault.has(skillId);
  if (!current.ok || (!current.ids.has(skillId) && !forgetOff)) return;
  current.ids.delete(skillId);
  if (forgetOff) current.offByDefault.delete(skillId);
  try {
    writeDisabledList(skillsDir, current.ids, current.offByDefault);
  } catch {
    // Left as it was: see above.
  }
}

export type SetSkillsOffByDefaultResult = { ok: true; changed: string[] } | { ok: false; code: "list_unreadable"; error: string };

/**
 * Put skills on the off-by-default list (#462): built-ins seeded off, and skills an admin turns back to the
 * default. Ids need not be installed yet (seeding writes the entry before the folder, so a crash part-way
 * leaves the skill off, never on). The caller holds the skills write lock. A list that can't be trusted is
 * never rewritten. Throws when the list can't be written.
 */
export function setMindStoneSkillsOffByDefault(skillsDir: string, skillIds: string[]): SetSkillsOffByDefaultResult {
  const current = readDisabledMindStoneSkills(skillsDir);
  if (!current.ok) {
    return { ok: false, code: "list_unreadable", error: `the list of disabled skills can't be read (${current.error.split(":")[0]}); fix or remove ${DISABLED_SKILLS_FILE} in the skills directory on the gateway host` };
  }
  const changed = [...new Set(skillIds)].filter((id) => !validateSkillId(id) && !current.offByDefault.has(id));
  if (changed.length === 0) return { ok: true, changed: [] };
  for (const id of changed) current.offByDefault.add(id);
  writeDisabledList(skillsDir, current.ids, current.offByDefault);
  return { ok: true, changed: changed.sort() };
}
