/**
 * Which skills are used (#462): the record an Admin's "turn off the ones not used" reads. Kept in the skills
 * directory, in a dot folder no skill id can name (`<skillsDir>/.usage/`), so every reader of the skills
 * finds it:
 *
 * - `since.json`: when this install started recording, written once (a missing or unreadable one is
 *   written again as now, which can only shorten the record, never lengthen it).
 * - `loaded-<id>.json`: the last time `skill_load` loaded that skill on a gateway turn. One file per skill,
 *   overwritten, at most once an hour. No user, conversation or count is kept.
 * - `full-form.json`: the last time a turn carried skills in full (no catalog, so no skill_load to count):
 *   a gateway turn on an install configured that way, and every terminal turn (`mindstone chat`, the TUI,
 *   App Engine from the CLI, the Pi adapter), each in the skills directory it read its skills from.
 *
 * - `write-failed.json`: the last time a record couldn't be written, kept where it can be, so a restart doesn't
 *   forget it. Whether the folder can be written at all is checked again (probeMindStoneSkillUsageWritable) at a
 *   gateway start and each time the Skills page reads its note: a folder that can't be written means unknown.
 *
 * Writing is best effort and never fails a turn; a write that fails is reported to the caller, which must
 * then treat usage as unknown. Reading never throws.
 */
import { lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { validateSkillId } from "./code.js";

export const SKILL_USAGE_DIRNAME = ".usage";
/** A record newer than this is not written again. */
export const SKILL_USAGE_WRITE_INTERVAL_MS = 60 * 60 * 1000;

export type MindStoneSkillUsage = {
  /** When recording started here; absent when it never did (or the file can't be read). */
  since?: string;
  /** The last gateway turn that carried skills in full. */
  fullFormAt?: string;
  /** Skill id to the last time skill_load loaded it. */
  lastLoaded: Record<string, string>;
  /** Files that are there but can't be read: whatever they held is unknown. */
  unreadable: string[];
  /** The last time a record couldn't be written (write-failed.json). */
  writeFailedAt?: string;
};

function usageDir(skillsDir: string): string {
  return join(skillsDir, SKILL_USAGE_DIRNAME);
}

/** The folder, made if missing; refused when it (or the skills directory's entry for it) is a link or not a folder. */
function ensureUsageDir(skillsDir: string): string {
  const dir = usageDir(skillsDir);
  try {
    const stat = lstatSync(dir);
    if (stat.isSymbolicLink() || !stat.isDirectory()) throw new Error(`${SKILL_USAGE_DIRNAME} in the skills directory is not a folder`);
    return dir;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  return dir;
}

function readAt(path: string): { at?: string; unreadable?: boolean } {
  try {
    const stat = lstatSync(path);
    if (!stat.isFile()) return { unreadable: true };
  } catch {
    return {};
  }
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8")) as { at?: unknown };
    return typeof parsed.at === "string" && Number.isFinite(Date.parse(parsed.at)) ? { at: parsed.at } : { unreadable: true };
  } catch {
    return { unreadable: true };
  }
}

function writeAt(dir: string, name: string, at: string): void {
  const path = join(dir, name);
  const temp = join(dir, `.${name}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`);
  try {
    writeFileSync(temp, `${JSON.stringify({ at })}\n`, { mode: 0o600 });
    renameSync(temp, path);
  } finally {
    rmSync(temp, { force: true });
  }
}

/** Writes `name` as `now` unless it holds a time less than an hour before `now`. Returns false when the write failed. */
function touch(skillsDir: string, name: string, now: number): boolean {
  try {
    const dir = ensureUsageDir(skillsDir);
    const current = readAt(join(dir, name));
    if (current.at && now - Date.parse(current.at) < SKILL_USAGE_WRITE_INTERVAL_MS && Date.parse(current.at) <= now) return true;
    writeAt(dir, name, new Date(now).toISOString());
    return true;
  } catch {
    noteWriteFailed(skillsDir, now);
    return false;
  }
}

/** Remembers on disk, where it can, that a record couldn't be written: best effort, never throws. */
function noteWriteFailed(skillsDir: string, now: number): void {
  try {
    writeAt(ensureUsageDir(skillsDir), "write-failed.json", new Date(now).toISOString());
  } catch {
    // The folder can't be written at all: the probe finds that again at every check.
  }
}

/**
 * Whether usage can be recorded here now: the folder is made if missing, and a file is written into it and removed.
 * False (and remembered where it can be) when not. Callers count a false as usage unknown.
 */
export function probeMindStoneSkillUsageWritable(skillsDir: string, now: number = Date.now()): boolean {
  try {
    const dir = ensureUsageDir(skillsDir);
    const probe = join(dir, `.probe.${process.pid}.${randomBytes(4).toString("hex")}`);
    writeFileSync(probe, "", { mode: 0o600 });
    rmSync(probe, { force: true });
    return true;
  } catch {
    noteWriteFailed(skillsDir, now);
    return false;
  }
}

/** skill_load loaded this skill now. False when it couldn't be recorded (the caller then counts usage as unknown). */
export function recordMindStoneSkillLoad(skillsDir: string, skillId: string, now: number = Date.now()): boolean {
  if (validateSkillId(skillId)) return false;
  return touch(skillsDir, `loaded-${skillId}.json`, now);
}

/** A gateway turn carried skills in full now. False when it couldn't be recorded. */
export function recordMindStoneSkillsFullForm(skillsDir: string, now: number = Date.now()): boolean {
  return touch(skillsDir, "full-form.json", now);
}

/**
 * When recording started: since.json, written as `now` when it is missing or can't be read. `ok` is false
 * when it couldn't be read or written (usage is then unknown).
 */
export function ensureMindStoneSkillUsageSince(skillsDir: string, now: number = Date.now()): { ok: boolean; since?: string } {
  // A folder that can't be written is not "ok" even with since.json there: nothing more will be recorded.
  if (!probeMindStoneSkillUsageWritable(skillsDir, now)) {
    const since = readAt(join(usageDir(skillsDir), "since.json")).at;
    return { ok: false, ...(since ? { since } : {}) };
  }
  try {
    const dir = ensureUsageDir(skillsDir);
    const current = readAt(join(dir, "since.json"));
    // A start in the future (a clock set back) can't be trusted either: it is started again now.
    if (current.at && Date.parse(current.at) <= now) return { ok: true, since: current.at };
    const since = new Date(now).toISOString();
    writeAt(dir, "since.json", since);
    return { ok: true, since };
  } catch {
    return { ok: false };
  }
}

/** What is recorded. Never throws; a folder that can't be listed is reported as unreadable. */
export function readMindStoneSkillUsage(skillsDir: string): MindStoneSkillUsage {
  const dir = usageDir(skillsDir);
  const out: MindStoneSkillUsage = { lastLoaded: {}, unreadable: [] };
  let names: string[];
  try {
    const stat = lstatSync(dir);
    if (stat.isSymbolicLink() || !stat.isDirectory()) return { ...out, unreadable: [SKILL_USAGE_DIRNAME] };
    names = readdirSync(dir);
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? out : { ...out, unreadable: [SKILL_USAGE_DIRNAME] };
  }
  for (const name of names) {
    if (name.startsWith(".")) continue;
    const read = readAt(join(dir, name));
    if (read.unreadable) {
      out.unreadable.push(name);
      continue;
    }
    if (!read.at) continue;
    if (name === "since.json") out.since = read.at;
    else if (name === "full-form.json") out.fullFormAt = read.at;
    else if (name === "write-failed.json") out.writeFailedAt = read.at;
    else {
      const match = /^loaded-(.+)\.json$/.exec(name);
      if (match && !validateSkillId(match[1]!)) out.lastLoaded[match[1]!] = read.at;
    }
  }
  return out;
}
