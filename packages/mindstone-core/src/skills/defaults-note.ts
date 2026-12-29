/**
 * The Skills page's note for an install upgraded from a release that turned more built-ins on (#462): "MindStone now
 * turns on only QA by default; N built-in skills are on here", with each of those skills, when it was last loaded,
 * which personas and workflows list it, and whether it went unused for the last 30 days. The Admin chooses which to
 * turn back to the default (off by default, never uninstalled), or keeps them; either closes the note for good.
 *
 * "Unused" is the automatic suggestion only, and unknown never counts as unused. A skill is unused when all of these
 * hold, and otherwise it isn't:
 * - recording has run 30 days here (`.usage/since.json`), no record is unreadable, the `.usage` folder can be written
 *   now (probed each time), and no record failed to be written in the last 30 days (this gateway's memory, or
 *   `.usage/write-failed.json`, which survives a restart);
 * - no gateway turn carried skills in full in the last 30 days (nothing could be loaded then);
 * - skill_load didn't load it in the last 30 days;
 * - it wasn't installed or turned on in the last 30 days (the admin audit log; a log that can't be read is unknown);
 * - no persona the config can make answer (the active one, a route's, an agent's own, a workflow step's) and no
 *   workflow step lists it; a persona or workflow that can't be read makes every skill's listing unknown.
 *
 * The note's state lives in the policy marker (`defaults-policy.json`, skills/defaults.ts).
 */
import { createHash } from "node:crypto";
import { readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { builtinMindStoneSkills, loadMindStoneSkillArtifact } from "./artifacts.js";
import { builtinSkillsOnNow, readSkillDefaultsPolicy, SKILL_DEFAULTS_POLICY_FILE, type SkillDefaultsPolicy } from "./defaults.js";
import { probeMindStoneSkillUsageWritable, readMindStoneSkillUsage } from "./usage.js";
import type { SkillLister, SkillListers } from "../persona/listed-by.js";

/** How long a skill must go unloaded, with recording running all that time, to count as unused. */
export const SKILL_UNUSED_WINDOW_MS = 30 * 24 * 60 * 60 * 1000;

export type SkillDefaultsNoteState = "open" | "kept" | "trimmed";

export type SkillDefaultsNoteSkill = {
  id: string;
  label: string;
  /** The last time skill_load loaded it, or null when there is no record. */
  lastLoad: string | null;
  /** The personas and workflows whose lists name it (any of them, active or not). */
  listedBy: SkillLister[];
  /** The automatic suggestion: unused for the last 30 days, as far as is known (see above). */
  unused: boolean;
  /** Why it isn't unused, when it isn't: "loaded", "listed", "recently_on", "unknown". */
  reason?: "loaded" | "listed" | "recently_on" | "unknown";
};

export type SkillDefaultsNote = {
  /** Whether the Skills page shows the note: an upgraded install, the note not closed, and a built-in other than qa on. */
  show: boolean;
  state: SkillDefaultsNoteState;
  /** When the install first ran with qa only on by default; absent without a marker. */
  policyAt?: string;
  /** The built-ins other than qa that were on then. */
  builtinsOnBefore: string[];
  usage: {
    since?: string;
    /** From when a skill can count as unused (since + 30 days). */
    judgeableFrom?: string;
    /** Whether "unused" can be worked out at all now; when not, `unknownReason` says why. */
    known: boolean;
    unknownReason?: "too_soon" | "not_recorded" | "unreadable" | "write_failed" | "full_form" | "listers_unreadable" | "audit_unreadable";
  };
  /** Every built-in other than qa that is on now, in id order. */
  skills: SkillDefaultsNoteSkill[];
  /** A fingerprint of everything above but `show`, the note's state included: a trim is refused when it changed since the Admin looked. */
  etag: string;
};

export type SkillDefaultsNoteInput = {
  skillsDir: string;
  /** Every persona and workflow that lists a skill (persona/listed-by.ts). */
  listers: SkillListers;
  /** The persona ids the config can make answer (workflow/load.ts referencedPersonaIds), lowercased or as written. */
  referencedPersonaIds: ReadonlySet<string>;
  /** When each skill was last installed or turned on, from the admin audit log; undefined when the log can't be read. */
  turnedOnAt?: ReadonlyMap<string, string>;
  /** This gateway failed to write a usage record at that time (ms). */
  writeFailedAt?: number;
  now?: number;
  /** Check that the usage folder can be written (on unless false: a test of the rest may turn it off). */
  probe?: boolean;
};

/** The note's state, from the marker file as written; "open" when it has none or can't be read. */
function noteState(skillsDir: string): SkillDefaultsNoteState {
  try {
    const state = (JSON.parse(readFileSync(join(skillsDir, SKILL_DEFAULTS_POLICY_FILE), "utf8")) as { note?: { state?: unknown } }).note?.state;
    return state === "kept" || state === "trimmed" ? state : "open";
  } catch {
    return "open";
  }
}

/** Everything the Skills page's note shows, worked out now. Never throws. */
export function skillDefaultsNote(input: SkillDefaultsNoteInput): SkillDefaultsNote {
  const now = input.now ?? Date.now();
  // Can usage be recorded now? A folder that can't be written means records may be missing: unknown, never unused.
  const writable = input.probe === false || probeMindStoneSkillUsageWritable(input.skillsDir, now);
  const policy: SkillDefaultsPolicy | undefined = readSkillDefaultsPolicy(input.skillsDir);
  const usage = readMindStoneSkillUsage(input.skillsDir);
  const windowStart = now - SKILL_UNUSED_WINDOW_MS;
  const since = usage.since ? Date.parse(usage.since) : undefined;
  let unknownReason: SkillDefaultsNote["usage"]["unknownReason"];
  if (usage.unreadable.length) unknownReason = "unreadable";
  else if (since === undefined) unknownReason = "not_recorded";
  else if (!writable || input.writeFailedAt !== undefined || (usage.writeFailedAt !== undefined && Date.parse(usage.writeFailedAt) > windowStart)) unknownReason = "write_failed";
  else if (since > windowStart || since > now) unknownReason = "too_soon";
  else if (usage.fullFormAt && Date.parse(usage.fullFormAt) > windowStart) unknownReason = "full_form";
  else if (input.listers.unreadable.length) unknownReason = "listers_unreadable";
  else if (!input.turnedOnAt) unknownReason = "audit_unreadable";
  const known = unknownReason === undefined;
  const referenced = new Set([...input.referencedPersonaIds].map((id) => id.toLowerCase()));
  const labels = new Map(builtinMindStoneSkills().map((skill) => [skill.artifact.id, skill.artifact.label]));
  const skills: SkillDefaultsNoteSkill[] = builtinSkillsOnNow(input.skillsDir).map((id) => {
    const loaded = loadMindStoneSkillArtifact(input.skillsDir, id, "installed");
    const label = loaded.ok ? loaded.skill.artifact.label : labels.get(id) ?? id;
    const lastLoad = usage.lastLoaded[id] ?? null;
    const listedBy = input.listers.bySkill[id] ?? [];
    // Listed by something that can answer a turn: a workflow step (any workflow can be routed to), or a persona the config names.
    const listedLive = listedBy.some((lister) => lister.kind === "workflow" || referenced.has(lister.id.toLowerCase()));
    const turnedOn = input.turnedOnAt?.get(id);
    let reason: SkillDefaultsNoteSkill["reason"];
    if (!known) reason = "unknown";
    else if (lastLoad && Date.parse(lastLoad) > windowStart) reason = "loaded";
    else if (listedLive) reason = "listed";
    else if (turnedOn && Date.parse(turnedOn) > windowStart) reason = "recently_on";
    return { id, label, lastLoad, listedBy, unused: reason === undefined, ...(reason ? { reason } : {}) };
  });
  const builtinsOnBefore = policy?.builtinsOnBefore ?? [];
  const state = noteState(input.skillsDir);
  const judgeableFrom = since !== undefined ? new Date(since + SKILL_UNUSED_WINDOW_MS).toISOString() : undefined;
  const body = {
    state,
    builtinsOnBefore,
    usage: { ...(usage.since ? { since: usage.since } : {}), ...(judgeableFrom ? { judgeableFrom } : {}), known, ...(unknownReason ? { unknownReason } : {}) },
    skills,
  };
  return {
    show: builtinsOnBefore.length > 0 && state === "open" && skills.length > 0,
    ...(policy?.at ? { policyAt: policy.at } : {}),
    ...body,
    etag: `"${createHash("sha256").update(JSON.stringify(body)).digest("hex").slice(0, 32)}"`,
  };
}

/** Closes the note for good ("kept" or "trimmed"), in the policy marker. Throws when there is no marker or it can't be written. */
export function closeSkillDefaultsNote(skillsDir: string, state: "kept" | "trimmed", now: Date = new Date()): void {
  const path = join(skillsDir, SKILL_DEFAULTS_POLICY_FILE);
  const current = JSON.parse(readFileSync(path, "utf8")) as Record<string, unknown>;
  if (!readSkillDefaultsPolicy(skillsDir)) throw new Error(`${SKILL_DEFAULTS_POLICY_FILE} can't be read`);
  const next = { ...current, note: { state, at: now.toISOString() } };
  const temp = `${path}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, `${JSON.stringify(next, null, 2)}\n`, { mode: 0o600 });
  renameSync(temp, path);
}

export type TrimCheck =
  | { ok: true; skills: { id: string; unused: boolean }[] }
  | { ok: false; status: 400 | 409; code: "invalid" | "default_skill" | "not_on" | "state_changed" | "note_closed"; error: string };

/**
 * Checks a trim against the note as it is now: a non-empty list of distinct ids, each a built-in other than qa that is
 * on now, and the etag the Admin saw unchanged. Each id is tagged with whether it was in the unused set now.
 */
export function checkSkillDefaultsTrim(note: SkillDefaultsNote, request: { skills?: unknown; etag?: unknown }): TrimCheck {
  const ids = request.skills;
  if (!Array.isArray(ids) || ids.length === 0 || !ids.every((id) => typeof id === "string") || new Set(ids).size !== ids.length) {
    return { ok: false, status: 400, code: "invalid", error: "skills must be a list of distinct skill ids, at least one" };
  }
  if (typeof request.etag !== "string" || !request.etag) return { ok: false, status: 400, code: "invalid", error: "etag must be the etag the list was read with" };
  // Kept or trimmed elsewhere (another tab, another Admin): the note is closed for good, and nothing more is turned off.
  if (note.state !== "open") return { ok: false, status: 409, code: "note_closed", error: `the note was closed (${note.state}) since the list was read; nothing was turned off` };
  if ((ids as string[]).includes("qa")) return { ok: false, status: 400, code: "default_skill", error: "qa is on by default and isn't turned off here; use Disable on the Skills page" };
  const on = new Map(note.skills.map((skill) => [skill.id, skill]));
  const notOn = (ids as string[]).filter((id) => !on.has(id));
  if (notOn.length) return { ok: false, status: 409, code: "not_on", error: `not a built-in skill that is on here: ${notOn.slice(0, 20).join(", ")}` };
  if (request.etag !== note.etag) return { ok: false, status: 409, code: "state_changed", error: "the skills changed since the list was read; read it again" };
  return { ok: true, skills: (ids as string[]).map((id) => ({ id, unused: on.get(id)!.unused })) };
}
