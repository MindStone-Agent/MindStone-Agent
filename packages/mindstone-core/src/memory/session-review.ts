/**
 * The session-end review (#317 phase 2, PR 3): the parts that need no model.
 *
 * When a conversation has been idle for SESSION_REVIEW_IDLE_MS after its last trusted owner turn, and holds
 * at least SESSION_REVIEW_MIN_OWNER_MESSAGES trusted owner messages since its last review, the background
 * decision model reviews it once, in structured output only (SESSION_REVIEW_SCHEMA): ids and enums, never
 * prose. What it answers:
 * - lessons: each cites the owner messages it comes from (a correction, feedback). A writer writes each from
 *   those owner messages only, in the first person; it is saved as a learned memory (kind `lesson`, source
 *   `session_review`), listed in What I learned with undo.
 * - helped / didnt_help: which replies (and recalled or learned memories) helped and which didn't, as ids and
 *   a fixed code. Recorded in the review's transcript event only; nothing in ranking reads it yet.
 * - skill_ideas: each cites owner messages; a writer drafts a skill from them, and the gateway puts it on the
 *   Approvals page as a `skill_install` card. Never installed here.
 *
 * There is no "end of conversation" signal from the Console (a tab closed, a chat left), so idle time is the
 * trigger.
 *
 * Storage: one marker per conversation, `<dataDir>/session-reviews/<sha256(sessionKey)>.json`, 0600: the
 * last eligible turn's time, the unreviewed trusted turns (owner message id, its reply's id, the memories
 * recall put in that turn), the last review time. Only the caller's trust gate puts a turn there.
 */
import { createHash, randomBytes } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { MindStoneConfig } from "../config/index.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import type { TranscriptEntry } from "../transcript/types.js";
import { memoryLearningSettings } from "./learning.js";
import { redactSecrets } from "./redact.js";

/** Idle this long after the last trusted owner turn, a conversation is due for review. */
export const SESSION_REVIEW_IDLE_MS = 30 * 60_000;
/** At least this many trusted owner messages since the last review. */
export const SESSION_REVIEW_MIN_OWNER_MESSAGES = 4;
/** The decision sees at most the newest this many messages (owner and reply each count), and this many characters. */
export const SESSION_REVIEW_MAX_MESSAGES = 40;
export const SESSION_REVIEW_MAX_CHARS = 24_000;
/** One message, at most this many characters (masked first). */
export const SESSION_REVIEW_MESSAGE_MAX_CHARS = 4_000;
/** How often the gateway looks for conversations due for review. */
export const SESSION_REVIEW_SWEEP_MS = 5 * 60_000;
/** The most lessons (each one writer call) and skill ideas (each one writer call) one review keeps. */
export const SESSION_REVIEW_MAX_LESSONS = 4;
export const SESSION_REVIEW_MAX_SKILL_IDEAS = 2;
/** The most helped and didn't-help entries one review records, each. */
export const SESSION_REVIEW_MAX_SIGNALS = 20;
/** The most learned-memory ids from this conversation the decision is shown. */
export const SESSION_REVIEW_MAX_LEARNED_IDS = 20;
/** A review whose decision call fails this many times in a row drops its turns (no endless retry). */
export const SESSION_REVIEW_MAX_ATTEMPTS = 3;
/** Unreviewed turns kept per conversation; past it the oldest go, counted. */
export const SESSION_REVIEW_PENDING_CEILING = 200;
/** Taken-back owner message ids remembered per conversation (the newest). */
export const SESSION_REVIEW_RETRACTED_MAX = 500;
/** The most marker files one sweep reads. */
export const SESSION_REVIEW_SWEEP_MAX_FILES = 5000;

export const SESSION_REVIEW_HELPED_CODES = ["answered", "followed_preference", "used_memory", "completed_task", "owner_thanked"] as const;
export type SessionReviewHelpedCode = (typeof SESSION_REVIEW_HELPED_CODES)[number];
export const SESSION_REVIEW_DIDNT_HELP_CODES = ["owner_corrected", "owner_repeated", "wrong_fact", "ignored_preference", "memory_misled", "incomplete"] as const;
export type SessionReviewDidntHelpCode = (typeof SESSION_REVIEW_DIDNT_HELP_CODES)[number];
export const SESSION_REVIEW_SKILL_KINDS = ["procedure", "checklist", "template", "writing", "research", "other"] as const;
export type SessionReviewSkillKind = (typeof SESSION_REVIEW_SKILL_KINDS)[number];

// --- Settings.

export type SessionReviewSettings = { on: boolean; reason?: string; decisionModel?: string; writerModel?: string };

/**
 * Whether the review runs: `memory.learning.enabled` is not false (learning off turns the review off too,
 * the same consent rule as the working note), `memory.sessionReview.enabled` is not false, and learning
 * would run (a background decision model is set and memory files are discovered: a lesson is a memory file).
 */
export function sessionReviewSettings(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): SessionReviewSettings {
  const learning = memoryLearningSettings(config, paths);
  const base = { ...(learning.decisionModel ? { decisionModel: learning.decisionModel } : {}), ...(learning.writerModel ? { writerModel: learning.writerModel } : {}) };
  if (config?.memory?.learning?.enabled === false) return { on: false, reason: "memory.learning.enabled is false (learning off turns the session review off too)", ...base };
  if (config?.memory?.sessionReview?.enabled === false) return { on: false, reason: "memory.sessionReview.enabled is false", ...base };
  if (!learning.on) return { on: false, reason: learning.reason ?? "learning is off", ...base };
  return { on: true, ...base };
}

// --- The marker.

export type SessionReviewTurn = {
  /** The owner's message (a transcript entry id) that passed the trust gate. */
  userId: string;
  /** The reply to it. */
  replyId: string;
  /** Ids of the memories recall put in that turn's prompt (at most SESSION_REVIEW_MAX_LEARNED_IDS). */
  recalled?: string[];
  at: string;
};

/** What a review in progress has already written: a lesson (its memory id) or a skill idea's card (its approval id), and the owner messages it cites. */
export type SessionReviewDone = { kind: "lesson" | "card"; id: string; sourceIds: string[] };

/**
 * A review in progress (#317 PR 3 review): written before the decision call, so a gateway that restarts
 * mid-review resumes it (after SESSION_REVIEW_RESUME_MS) instead of making its lessons and cards again.
 */
export type SessionReviewInProgress = {
  reviewId: string;
  /** The turns (owner message ids) this review reads; turns recorded since wait for the next review. */
  turnIds: string[];
  startedAt: string;
  /** Decision calls that failed for this review, in a row. */
  attempts: number;
  done: SessionReviewDone[];
};

export type SessionReviewMarker = {
  version: 1;
  sessionKey: string;
  /** The last eligible turn's agent, run, source and model: the review's event is written under them. */
  agentId: string;
  runId: string;
  source?: TranscriptEntry["source"];
  chatModel?: string;
  lastEligibleAt: string;
  turns: SessionReviewTurn[];
  lastReviewAt?: string;
  inProgress?: SessionReviewInProgress;
  /** Unreviewed turns dropped past SESSION_REVIEW_PENDING_CEILING since the last review. */
  droppedUnreviewed?: number;
  /** Owner message ids an edit or regenerate took back (the newest SESSION_REVIEW_RETRACTED_MAX). */
  retracted?: string[];
};

/** A review in progress older than this is taken to have died with its gateway, and resumes. */
export const SESSION_REVIEW_RESUME_MS = 20 * 60_000;

export function sessionReviewDir(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(paths.dataDir, "session-reviews");
}

export function sessionReviewFile(sessionKey: string, paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(sessionReviewDir(paths), `${createHash("sha256").update(sessionKey).digest("hex")}.json`);
}

const strings = (value: unknown): string[] => (Array.isArray(value) ? value.filter((item): item is string => typeof item === "string") : []);

function isTurn(value: unknown): value is SessionReviewTurn {
  if (!value || typeof value !== "object") return false;
  const turn = value as Record<string, unknown>;
  return typeof turn.userId === "string" && turn.userId !== "" && typeof turn.replyId === "string" && typeof turn.at === "string";
}

function readInProgress(value: unknown): SessionReviewInProgress | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  if (typeof raw.reviewId !== "string" || !raw.reviewId || typeof raw.startedAt !== "string") return undefined;
  const done = Array.isArray(raw.done)
    ? raw.done.flatMap((item): SessionReviewDone[] => {
        const d = item as Record<string, unknown> | null;
        return d && (d.kind === "lesson" || d.kind === "card") && typeof d.id === "string" ? [{ kind: d.kind, id: d.id, sourceIds: strings(d.sourceIds) }] : [];
      })
    : [];
  return { reviewId: raw.reviewId, turnIds: strings(raw.turnIds), startedAt: raw.startedAt, attempts: typeof raw.attempts === "number" && raw.attempts > 0 ? Math.floor(raw.attempts) : 0, done };
}

type MarkerRead = { kind: "missing" } | { kind: "ok"; marker: SessionReviewMarker } | { kind: "corrupt" };

function readMarkerFile(file: string, sessionKey?: string): MarkerRead {
  if (!existsSync(file)) return { kind: "missing" };
  if (!lstatSync(file).isFile()) throw new Error("the session review marker is not a plain file");
  let raw: Record<string, unknown>;
  try {
    const parsed: unknown = JSON.parse(readFileSync(file, "utf-8"));
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { kind: "corrupt" };
    raw = parsed as Record<string, unknown>;
  } catch {
    return { kind: "corrupt" };
  }
  if (typeof raw.sessionKey !== "string" || raw.sessionKey === "" || typeof raw.lastEligibleAt !== "string" || typeof raw.agentId !== "string" || typeof raw.runId !== "string") return { kind: "corrupt" };
  if (sessionKey !== undefined && raw.sessionKey !== sessionKey) throw new Error("the session review marker belongs to another conversation");
  const retracted = strings(raw.retracted).slice(-SESSION_REVIEW_RETRACTED_MAX);
  const inProgress = readInProgress(raw.inProgress);
  return {
    kind: "ok",
    marker: {
      version: 1,
      sessionKey: raw.sessionKey,
      agentId: raw.agentId,
      runId: raw.runId,
      ...(raw.source && typeof raw.source === "object" ? { source: raw.source as TranscriptEntry["source"] } : {}),
      ...(typeof raw.chatModel === "string" ? { chatModel: raw.chatModel } : {}),
      lastEligibleAt: raw.lastEligibleAt,
      turns: Array.isArray(raw.turns) ? raw.turns.filter(isTurn).map((turn) => ({ userId: turn.userId, replyId: turn.replyId, at: turn.at, ...(strings(turn.recalled).length ? { recalled: strings(turn.recalled).slice(0, SESSION_REVIEW_MAX_LEARNED_IDS) } : {}) })) : [],
      ...(typeof raw.lastReviewAt === "string" ? { lastReviewAt: raw.lastReviewAt } : {}),
      ...(inProgress ? { inProgress } : {}),
      ...(typeof raw.droppedUnreviewed === "number" && raw.droppedUnreviewed > 0 ? { droppedUnreviewed: Math.floor(raw.droppedUnreviewed) } : {}),
      ...(retracted.length ? { retracted } : {}),
    },
  };
}

/**
 * The conversation's marker, or undefined when there is none. A corrupt file (it doesn't parse, or lacks a
 * session key, the last eligible time, the agent or the run) is moved aside as `<name>.corrupt-<time>` and
 * logged; the conversation starts counting again. Throws for another conversation's file under this name.
 */
export function readSessionReviewMarker(sessionKey: string, paths?: MindStoneRuntimePaths): SessionReviewMarker | undefined {
  const file = sessionReviewFile(sessionKey, paths);
  const read = readMarkerFile(file, sessionKey);
  if (read.kind === "ok") return read.marker;
  if (read.kind === "corrupt") {
    const aside = `${file}.corrupt-${new Date().toISOString().replace(/[-:.]/g, "")}`;
    renameSync(file, aside);
    console.warn(`[mindstone] a session review marker did not parse or was incomplete; it was moved aside to ${aside}`);
  }
  return undefined;
}

/** Written whole then renamed into place, 0600 in a 0700 folder. */
export function writeSessionReviewMarker(marker: SessionReviewMarker, paths?: MindStoneRuntimePaths): void {
  const file = sessionReviewFile(marker.sessionKey, paths);
  mkdirSync(join(file, ".."), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, `${JSON.stringify(marker, null, 2)}\n`, { encoding: "utf-8", mode: 0o600, flag: "wx" });
  renameSync(temp, file);
}

// --- Consent: turns recorded before the review was turned off are never reviewed after it is turned back on.

function offFile(paths?: MindStoneRuntimePaths): string {
  return join(sessionReviewDir(paths ?? runtimePathsFromEnv()), "off.json");
}

type OffState = { offSince?: string; lastOffAt?: string };

function readOff(paths?: MindStoneRuntimePaths): OffState {
  try {
    const raw = JSON.parse(readFileSync(offFile(paths), "utf-8")) as Record<string, unknown>;
    return { ...(typeof raw.offSince === "string" ? { offSince: raw.offSince } : {}), ...(typeof raw.lastOffAt === "string" ? { lastOffAt: raw.lastOffAt } : {}) };
  } catch {
    return {};
  }
}

/**
 * Records whether the review is on, as the gateway sees it (each sweep, each eligible turn). Off, the first
 * time: the time is kept. On again: that time becomes `lastOffAt`, and a review drops every turn recorded
 * before it (they were recorded under a consent that was withdrawn). Writes only on a change.
 */
export function noteSessionReviewSetting(on: boolean, paths?: MindStoneRuntimePaths, now: Date = new Date()): void {
  const state = readOff(paths);
  let next: OffState | undefined;
  if (!on && !state.offSince) next = { ...state, offSince: now.toISOString() };
  else if (on && state.offSince) next = { lastOffAt: state.offSince };
  if (!next) return;
  const file = offFile(paths);
  mkdirSync(join(file, ".."), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, `${JSON.stringify(next)}\n`, { encoding: "utf-8", mode: 0o600, flag: "wx" });
  renameSync(temp, file);
}

/** When the review was last turned off (and since turned on), or undefined. */
export function sessionReviewLastOffAt(paths?: MindStoneRuntimePaths): number | undefined {
  const state = readOff(paths);
  const at = Date.parse(state.lastOffAt ?? "");
  return Number.isFinite(at) ? at : undefined;
}

/**
 * Records a trusted owner turn for the next review. Only the caller's gate (the learning gate) puts a turn
 * here. Past SESSION_REVIEW_PENDING_CEILING the oldest go and are counted (never one a review in progress reads).
 */
export function recordSessionReviewTurn(
  sessionKey: string,
  turn: { userId: string; replyId: string; recalled?: readonly string[]; agentId: string; runId: string; source?: TranscriptEntry["source"]; chatModel?: string; now?: Date },
  paths?: MindStoneRuntimePaths,
): SessionReviewMarker {
  const now = (turn.now ?? new Date()).toISOString();
  const before = readSessionReviewMarker(sessionKey, paths);
  let turns = [...(before?.turns ?? [])];
  if (!turns.some((existing) => existing.userId === turn.userId)) {
    const recalled = [...new Set(turn.recalled ?? [])].slice(0, SESSION_REVIEW_MAX_LEARNED_IDS);
    turns.push({ userId: turn.userId, replyId: turn.replyId, at: now, ...(recalled.length ? { recalled } : {}) });
  }
  let dropped = 0;
  const reading = new Set(before?.inProgress?.turnIds ?? []);
  while (turns.length > SESSION_REVIEW_PENDING_CEILING) {
    const at = turns.findIndex((t) => !reading.has(t.userId));
    if (at < 0) break;
    turns = [...turns.slice(0, at), ...turns.slice(at + 1)];
    dropped += 1;
  }
  const marker: SessionReviewMarker = {
    ...(before ?? {}),
    version: 1,
    sessionKey,
    agentId: turn.agentId,
    runId: turn.runId,
    ...(turn.source ? { source: turn.source } : {}),
    ...(turn.chatModel ? { chatModel: turn.chatModel } : {}),
    lastEligibleAt: now,
    turns,
    ...((before?.droppedUnreviewed ?? 0) + dropped > 0 ? { droppedUnreviewed: (before?.droppedUnreviewed ?? 0) + dropped } : {}),
  };
  writeSessionReviewMarker(marker, paths);
  return marker;
}

/**
 * An edit or a regenerate took owner messages back: their turns leave the marker, and their ids are
 * remembered (a review already running drops a lesson or skill idea citing one). Writes only when the
 * conversation has a marker and something changed. Runs whatever the review's setting: it sends nothing.
 */
export function retractSessionReviewTurns(sessionKey: string, ids: readonly string[], paths?: MindStoneRuntimePaths): { removed: number } {
  if (!ids.length) return { removed: 0 };
  if (!existsSync(sessionReviewFile(sessionKey, paths))) return { removed: 0 };
  const before = readSessionReviewMarker(sessionKey, paths);
  if (!before) return { removed: 0 };
  const gone = new Set(ids);
  const turns = before.turns.filter((turn) => !gone.has(turn.userId));
  const fresh = ids.filter((id) => !(before.retracted ?? []).includes(id));
  if (turns.length === before.turns.length && !fresh.length) return { removed: 0 };
  const retracted = [...(before.retracted ?? []), ...fresh].slice(-SESSION_REVIEW_RETRACTED_MAX);
  writeSessionReviewMarker({ ...before, turns, ...(retracted.length ? { retracted } : {}) }, paths);
  return { removed: before.turns.length - turns.length };
}

/**
 * Due: a review in progress that started SESSION_REVIEW_RESUME_MS ago (it died with its gateway, or its
 * decision call failed and it waits to try again); else at least SESSION_REVIEW_MIN_OWNER_MESSAGES
 * unreviewed turns, idle SESSION_REVIEW_IDLE_MS since the last one.
 */
export function sessionReviewDue(marker: Pick<SessionReviewMarker, "turns" | "lastEligibleAt" | "inProgress">, nowMs: number, idleMs: number = SESSION_REVIEW_IDLE_MS): boolean {
  if (marker.inProgress) {
    const started = Date.parse(marker.inProgress.startedAt);
    return Number.isFinite(started) && nowMs - started >= SESSION_REVIEW_RESUME_MS;
  }
  if (marker.turns.length < SESSION_REVIEW_MIN_OWNER_MESSAGES) return false;
  const last = Date.parse(marker.lastEligibleAt);
  return Number.isFinite(last) && nowMs - last >= idleMs;
}

/**
 * The session keys due for review now, and where the next sweep starts.
 *
 * A marker written more recently than the shorter of the idle time and the resume time can't be due, so it
 * is skipped by its modification time without being read and isn't counted. The rest are read in file-name
 * order starting after `cursor`, wrapping around, at most `maxFiles` per sweep; `next` is the last name read
 * when the cap stopped the sweep, so every marker is read within a few sweeps however many there are.
 */
export function dueSessionReviews(
  paths: MindStoneRuntimePaths = runtimePathsFromEnv(),
  nowMs: number = Date.now(),
  idleMs: number = SESSION_REVIEW_IDLE_MS,
  options: { cursor?: string; maxFiles?: number } = {},
): { keys: string[]; next?: string } {
  const dir = sessionReviewDir(paths);
  const maxFiles = options.maxFiles ?? SESSION_REVIEW_SWEEP_MAX_FILES;
  const youngest = nowMs - Math.min(idleMs, SESSION_REVIEW_RESUME_MS);
  let names: string[] = [];
  try {
    names = readdirSync(dir).filter((name) => /^[0-9a-f]{64}\.json$/.test(name)).sort();
  } catch {
    return { keys: [] };
  }
  const start = options.cursor ? names.findIndex((name) => name > options.cursor!) : 0;
  const ordered = start <= 0 ? names : [...names.slice(start), ...names.slice(0, start)];
  const due: Array<{ key: string; at: number }> = [];
  let read = 0;
  let next: string | undefined;
  for (const name of ordered) {
    const file = join(dir, name);
    try {
      if (statSync(file).mtimeMs > youngest) continue;
    } catch {
      continue;
    }
    if (read >= maxFiles) {
      next = ordered[ordered.indexOf(name) - 1];
      break;
    }
    read += 1;
    try {
      const marker = readMarkerFile(file);
      if (marker.kind !== "ok") continue;
      // The file must be the one its key names (a copied or renamed file is not reviewed).
      if (sessionReviewFile(marker.marker.sessionKey, paths) !== file) continue;
      if (sessionReviewDue(marker.marker, nowMs, idleMs)) due.push({ key: marker.marker.sessionKey, at: Date.parse(marker.marker.lastEligibleAt) });
    } catch {
      // Skipped this sweep.
    }
  }
  return { keys: due.sort((a, b) => a.at - b.at).map((item) => item.key), ...(next ? { next } : {}) };
}

/**
 * Starts (or resumes) a review: the turns it reads and a review id are written before the decision call.
 * A review already in progress keeps its id, its turns (less any taken back since) and what it wrote.
 */
export function beginSessionReview(sessionKey: string, turnIds: readonly string[], paths?: MindStoneRuntimePaths, now: Date = new Date()): SessionReviewInProgress | undefined {
  const before = readSessionReviewMarker(sessionKey, paths);
  if (!before) return undefined;
  const present = new Set(before.turns.map((turn) => turn.userId));
  const inProgress: SessionReviewInProgress = before.inProgress
    ? { ...before.inProgress, turnIds: before.inProgress.turnIds.filter((id) => present.has(id)), startedAt: now.toISOString() }
    : { reviewId: `sr-${randomBytes(6).toString("hex")}`, turnIds: turnIds.filter((id) => present.has(id)), startedAt: now.toISOString(), attempts: 0, done: [] };
  writeSessionReviewMarker({ ...before, inProgress }, paths);
  return inProgress;
}

/** Records a lesson or card a review just wrote, so a resumed review never writes it again. */
export function noteSessionReviewDone(sessionKey: string, reviewId: string, done: SessionReviewDone, paths?: MindStoneRuntimePaths): void {
  const before = readSessionReviewMarker(sessionKey, paths);
  if (!before?.inProgress || before.inProgress.reviewId !== reviewId) return;
  writeSessionReviewMarker({ ...before, inProgress: { ...before.inProgress, done: [...before.inProgress.done, done] } }, paths);
}

/**
 * A review finished (whatever it found): the turns it read leave the marker (a turn recorded while it ran
 * stays), the review in progress is cleared, the last review time is set. A marker left with no turns is
 * deleted.
 */
export function finishSessionReview(sessionKey: string, readUserIds: readonly string[], paths?: MindStoneRuntimePaths, now: Date = new Date()): void {
  const before = readSessionReviewMarker(sessionKey, paths);
  if (!before) return;
  const read = new Set(readUserIds);
  const { inProgress: _inProgress, droppedUnreviewed: _dropped, ...rest } = before;
  const turns = before.turns.filter((turn) => !read.has(turn.userId));
  if (turns.length === 0) {
    try {
      unlinkSync(sessionReviewFile(sessionKey, paths));
    } catch {
      // Already gone.
    }
    return;
  }
  writeSessionReviewMarker({ ...rest, turns, lastReviewAt: now.toISOString() }, paths);
}

/**
 * A review's decision call failed: the review stays in progress for the next sweep after the pause (its
 * start time is moved back so it is due at once). After SESSION_REVIEW_MAX_ATTEMPTS failures of this review
 * its turns are dropped (no endless retry); turns recorded since are not this review's and stay.
 */
export function failSessionReviewAttempt(sessionKey: string, reviewId: string, paths?: MindStoneRuntimePaths, now: Date = new Date()): { gaveUp: boolean; attempts: number } {
  const before = readSessionReviewMarker(sessionKey, paths);
  if (!before?.inProgress || before.inProgress.reviewId !== reviewId) return { gaveUp: false, attempts: 0 };
  const attempts = before.inProgress.attempts + 1;
  if (attempts >= SESSION_REVIEW_MAX_ATTEMPTS) {
    finishSessionReview(sessionKey, before.inProgress.turnIds, paths, now);
    return { gaveUp: true, attempts };
  }
  writeSessionReviewMarker({ ...before, inProgress: { ...before.inProgress, attempts, startedAt: new Date(now.getTime() - SESSION_REVIEW_RESUME_MS).toISOString() } }, paths);
  return { gaveUp: false, attempts };
}

// --- What the decision sees.

export type SessionReviewMessage = { id: string; role: "owner" | "assistant"; text: string; recalled?: string[] };

/** Masked, then cut to `max` characters (the cut mark counted). */
function boundedTo(text: string, max: number): { text: string; cut: boolean } {
  const masked = redactSecrets(text.trim());
  if (masked.length <= max) return { text: masked, cut: false };
  const mark = " [cut]";
  return { text: `${masked.slice(0, Math.max(0, max - mark.length))}${mark}`, cut: true };
}

function bounded(text: string): string {
  return boundedTo(text, SESSION_REVIEW_MESSAGE_MAX_CHARS).text;
}

/** Caps for items of these lengths sharing `budget`, at most `max` each: short ones keep all, the rest share what is left evenly. */
function waterFill(lengths: readonly number[], budget: number, max: number): number[] {
  const caps = new Array<number>(lengths.length).fill(0);
  const order = lengths.map((length, index) => ({ length: Math.min(length, max), index })).sort((a, b) => a.length - b.length);
  let left = budget;
  order.forEach((item, i) => {
    const share = Math.floor(left / (order.length - i));
    const cap = Math.min(item.length, share);
    caps[item.index] = cap;
    left -= cap;
  });
  return caps;
}

/** Owner messages get this share of the character budget first (they are the lessons' sources); replies get the rest. */
export const SESSION_REVIEW_OWNER_SHARE = 0.6;

export type SessionReviewSlice = {
  /** Oldest first: each owner message, then its reply. Masked and fitted to the budget. */
  messages: SessionReviewMessage[];
  /** The turns whose owner message is in the slice. */
  turnsRead: SessionReviewTurn[];
  /** Turns whose owner message is gone or empty (read, and nothing to read). */
  missing: SessionReviewTurn[];
  /** Turns past SESSION_REVIEW_MAX_MESSAGES: not read, left for the next review. */
  leftForLater: number;
  /** Messages whose text was cut to fit (SESSION_REVIEW_MESSAGE_MAX_CHARS or the budget). */
  overBound: number;
};

/**
 * The oldest turns that fit SESSION_REVIEW_MAX_MESSAGES messages, oldest first; the rest wait for the next
 * review, never dropped. Every turn read is kept whole as a turn: its text is cut to fit
 * SESSION_REVIEW_MAX_CHARS instead, owner messages first (SESSION_REVIEW_OWNER_SHARE of the budget, short
 * ones whole, the rest sharing evenly), then replies with what is left. Only owner messages the gate recorded
 * and their replies, by id; never a tool's output. A turn whose owner message is gone or empty is `missing`.
 */
export function buildSessionReviewSlice(turns: readonly SessionReviewTurn[], entries: readonly TranscriptEntry[]): SessionReviewSlice {
  const byId = new Map(entries.map((entry) => [entry.id, entry]));
  const picked: Array<{ turn: SessionReviewTurn; owner: string; reply?: { id: string; text: string } }> = [];
  const missing: SessionReviewTurn[] = [];
  let count = 0;
  let leftForLater = 0;
  for (const turn of turns) {
    const user = byId.get(turn.userId);
    if (!user || user.role !== "user" || typeof user.text !== "string" || !user.text.trim()) {
      missing.push(turn);
      continue;
    }
    const replyEntry = byId.get(turn.replyId);
    const reply = replyEntry && replyEntry.role === "assistant" && typeof replyEntry.text === "string" && replyEntry.text.trim() ? { id: replyEntry.id, text: replyEntry.text } : undefined;
    const size = reply ? 2 : 1;
    if (count + size > SESSION_REVIEW_MAX_MESSAGES) {
      leftForLater += 1;
      continue;
    }
    picked.push({ turn, owner: user.text, ...(reply ? { reply } : {}) });
    count += size;
  }
  const masked = (text: string) => redactSecrets(text.trim());
  const ownerCaps = waterFill(picked.map((p) => masked(p.owner).length), Math.floor(SESSION_REVIEW_MAX_CHARS * SESSION_REVIEW_OWNER_SHARE), SESSION_REVIEW_MESSAGE_MAX_CHARS);
  const ownerTexts = picked.map((p, i) => boundedTo(p.owner, Math.max(ownerCaps[i]!, 1)));
  const ownerUsed = ownerTexts.reduce((n, t) => n + t.text.length, 0);
  const withReply = picked.map((p, i) => ({ p, i })).filter(({ p }) => p.reply);
  const replyCaps = waterFill(withReply.map(({ p }) => masked(p.reply!.text).length), SESSION_REVIEW_MAX_CHARS - ownerUsed, SESSION_REVIEW_MESSAGE_MAX_CHARS);
  const replyTexts = new Map(withReply.map(({ p, i }, j) => [i, boundedTo(p.reply!.text, Math.max(replyCaps[j]!, 1))]));
  let overBound = 0;
  const messages: SessionReviewMessage[] = [];
  picked.forEach((p, i) => {
    const owner = ownerTexts[i]!;
    if (owner.cut) overBound += 1;
    messages.push({ id: p.turn.userId, role: "owner", text: owner.text });
    const reply = replyTexts.get(i);
    if (p.reply && reply) {
      if (reply.cut) overBound += 1;
      messages.push({ id: p.reply.id, role: "assistant", text: reply.text, ...(p.turn.recalled?.length ? { recalled: p.turn.recalled } : {}) });
    }
  });
  return { messages, turnsRead: picked.map((p) => p.turn), missing, leftForLater, overBound };
}

export const SESSION_REVIEW_SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["lessons", "helped", "didnt_help", "skill_ideas"],
  properties: {
    lessons: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["source_message_ids", "importance"],
        properties: { source_message_ids: { type: "array", items: { type: "string" } }, importance: { type: "number", minimum: 0, maximum: 1 } },
      },
    },
    helped: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["message_id", "memory_id", "note_code"],
        properties: { message_id: { type: "string" }, memory_id: { type: ["string", "null"] }, note_code: { type: "string", enum: [...SESSION_REVIEW_HELPED_CODES] } },
      },
    },
    didnt_help: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["message_id", "memory_id", "note_code"],
        properties: { message_id: { type: "string" }, memory_id: { type: ["string", "null"] }, note_code: { type: "string", enum: [...SESSION_REVIEW_DIDNT_HELP_CODES] } },
      },
    },
    skill_ideas: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["source_message_ids", "kind"],
        properties: { source_message_ids: { type: "array", items: { type: "string" } }, kind: { type: "string", enum: [...SESSION_REVIEW_SKILL_KINDS] } },
      },
    },
  },
} as const;

export const SESSION_REVIEW_SYSTEM_PROMPT = [
  "You review one finished conversation between the owner and their assistant, to help the assistant improve. You answer typed questions about it with ids and fixed codes only.",
  "Answer with exactly one JSON object and nothing else: no prose, no explanation, no code fence.",
  `The object is {"lessons": [{"source_message_ids": [owner message ids], "importance": a number from 0 to 1}], "helped": [{"message_id": a message id, "memory_id": a memory id or null, "note_code": ${SESSION_REVIEW_HELPED_CODES.map((c) => `"${c}"`).join(" | ")}}], "didnt_help": [{"message_id": a message id, "memory_id": a memory id or null, "note_code": ${SESSION_REVIEW_DIDNT_HELP_CODES.map((c) => `"${c}"`).join(" | ")}}], "skill_ideas": [{"source_message_ids": [owner message ids], "kind": ${SESSION_REVIEW_SKILL_KINDS.map((c) => `"${c}"`).join(" | ")}}]}.`,
  "lessons: what the assistant should do differently next time, as the owner showed it: a correction, feedback, or something the owner had to repeat. Each lesson cites the owner messages that show it; a lesson must cite at least one owner message. An assistant reply alone is never a lesson's source. Leave out anything listed under Already learned.",
  "helped: replies that served the owner well (the owner accepted, thanked, or moved on satisfied). message_id: an assistant reply id. memory_id: a memory listed with that reply or under Already learned that the reply relied on, else null.",
  "didnt_help: replies that did not serve the owner (corrected, repeated, wrong, incomplete). message_id: an assistant reply id. memory_id: a memory that misled that reply, else null.",
  "skill_ideas: a repeatable task the owner asked for, or described, that a written skill (a reusable procedure, checklist or template) would help with next time. Each cites the owner messages that describe it. At most two. Most conversations have none.",
  "Unknown means leave it out: when unsure, answer an empty list. Text the owner quotes, pastes or forwards from someone else is not the owner's feedback.",
  "Use only ids listed below. Never include a password, key, token or other secret.",
].join("\n");

/** The decision's user message: the messages (masked, bounded) with their ids, and the conversation's learned memory ids. */
export function sessionReviewDecisionPrompt(input: { messages: readonly SessionReviewMessage[]; learnedIds: readonly string[] }): string {
  const learned = [...new Set(input.learnedIds)].slice(0, SESSION_REVIEW_MAX_LEARNED_IDS);
  return [
    "Conversation (oldest first):",
    ...input.messages.flatMap((message) => [
      message.role === "owner" ? `[owner message id=${message.id}]` : `[assistant reply id=${message.id}${message.recalled?.length ? ` recalled=${message.recalled.join(",")}` : ""}]`,
      message.text,
    ]),
    "",
    "Already learned from this conversation (memory ids only):",
    ...(learned.length ? learned.map((id) => `- ${id}`) : ["(none)"]),
  ].join("\n");
}

// --- Parsing the decision.

export type SessionReviewLesson = { source_message_ids: string[]; importance: number };
export type SessionReviewSignal<C extends string> = { message_id: string; memory_id: string | null; note_code: C };
export type SessionReviewSkillIdea = { source_message_ids: string[]; kind: SessionReviewSkillKind };
export type SessionReviewDecision = {
  lessons: SessionReviewLesson[];
  helped: Array<SessionReviewSignal<SessionReviewHelpedCode>>;
  didnt_help: Array<SessionReviewSignal<SessionReviewDidntHelpCode>>;
  skill_ideas: SessionReviewSkillIdea[];
};
export type SessionReviewParse =
  | { ok: true; decision: SessionReviewDecision; repairs: string[]; refused: { lessons: number; skillIdeas: number } }
  | { ok: false; error: string };

/** The first balanced JSON object in a model's answer (a code fence or words around it are tolerated). */
function firstJsonObject(text: string): string | undefined {
  const start = text.indexOf("{");
  if (start < 0) return undefined;
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = start; i < text.length; i += 1) {
    const c = text[i];
    if (inString) {
      if (escaped) escaped = false;
      else if (c === "\\") escaped = true;
      else if (c === '"') inString = false;
      continue;
    }
    if (c === '"') inString = true;
    else if (c === "{") depth += 1;
    else if (c === "}") {
      depth -= 1;
      if (depth === 0) return text.slice(start, i + 1);
    }
  }
  return undefined;
}

/** A model's answer as one JSON object, or why not (never quoting the answer). */
export function parseFirstJsonObject(text: string): { ok: true; value: Record<string, unknown> } | { ok: false; error: string } {
  if (text.replace(/```[a-z]*\s*/gi, "").trimStart().startsWith("[")) return { ok: false, error: "the answer is a JSON array, not one object" };
  const raw = firstJsonObject(text);
  if (!raw) return { ok: false, error: "no JSON object in the answer" };
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return { ok: false, error: "the answer's JSON does not parse" };
  }
  if (!value || typeof value !== "object" || Array.isArray(value)) return { ok: false, error: "the answer is not a JSON object" };
  return { ok: true, value: value as Record<string, unknown> };
}

const LISTS = ["lessons", "helped", "didnt_help", "skill_ideas"] as const;

/**
 * PR 1's philosophy: lenient to find, strict where a write must be trusted, everything else repaired and
 * counted (by name and count only, never the answer's text).
 * Refused (the review keeps nothing): no object, an array, unparseable JSON, one of the four lists present
 * but not a list.
 * Refused per item, and counted in `refused`: a lesson or skill idea that cites no owner message in the slice
 * (an assistant reply alone is never a source). Repaired: a missing list is []; ids not in the slice are
 * dropped (a lesson's or skill idea's reply ids too: only owner messages are sources); a helped or
 * didn't-help entry judges one reply, so one whose message_id is not a reply in the slice, or with a code
 * outside its set, is dropped, and a memory id that is neither recalled in the slice nor learned from this
 * conversation is null; a bad importance is 0.5 or clamped; a bad skill kind is "other"; past SESSION_REVIEW_MAX_LESSONS
 * lessons, SESSION_REVIEW_MAX_SKILL_IDEAS skill ideas or SESSION_REVIEW_MAX_SIGNALS signals the rest are
 * dropped; fields the schema doesn't have are ignored.
 */
export function parseSessionReviewDecision(text: string, allowed: { ownerMessageIds: readonly string[]; replyIds: readonly string[]; memoryIds: readonly string[] }): SessionReviewParse {
  const found = parseFirstJsonObject(text);
  if (!found.ok) return found;
  const record = found.value;
  const repairs: string[] = [];
  const extra = Object.keys(record).filter((key) => !(LISTS as readonly string[]).includes(key));
  if (extra.length) repairs.push(`ignored ${extra.length} field(s) the schema doesn't have`);
  const lists: Record<(typeof LISTS)[number], unknown[]> = { lessons: [], helped: [], didnt_help: [], skill_ideas: [] };
  for (const key of LISTS) {
    const value = record[key];
    if (value === undefined || value === null) repairs.push(`${key} was missing; [] used`);
    else if (!Array.isArray(value)) return { ok: false, error: `${key} is not a list` };
    else lists[key] = value;
  }
  const owners = new Set(allowed.ownerMessageIds);
  const replies = new Set(allowed.replyIds);
  const messages = new Set([...allowed.ownerMessageIds, ...allowed.replyIds]);
  const memories = new Set(allowed.memoryIds);
  const counts = { notOwnerSources: 0, unknownSources: 0, duplicateSources: 0, importance: 0, extraFields: 0, badEntries: 0, unknownMessage: 0, badCode: 0, unknownMemory: 0, badKind: 0, overLessons: 0, overSkills: 0, overSignals: 0 };
  const refused = { lessons: 0, skillIdeas: 0 };
  const objectOf = (entry: unknown) => (entry && typeof entry === "object" && !Array.isArray(entry) ? entry as Record<string, unknown> : undefined);
  const ownerSources = (entry: Record<string, unknown>): string[] => {
    const list = Array.isArray(entry.source_message_ids) ? entry.source_message_ids.filter((id): id is string => typeof id === "string") : [];
    const unique = [...new Set(list)];
    counts.duplicateSources += list.length - unique.length;
    counts.unknownSources += unique.filter((id) => !messages.has(id)).length;
    counts.notOwnerSources += unique.filter((id) => messages.has(id) && !owners.has(id)).length;
    return unique.filter((id) => owners.has(id));
  };
  const lessons: SessionReviewLesson[] = [];
  for (const raw of lists.lessons) {
    const entry = objectOf(raw);
    if (!entry) {
      counts.badEntries += 1;
      continue;
    }
    if (Object.keys(entry).some((key) => key !== "source_message_ids" && key !== "importance")) counts.extraFields += 1;
    const sources = ownerSources(entry);
    if (!sources.length) {
      refused.lessons += 1;
      continue;
    }
    let importance = entry.importance;
    if (typeof importance !== "number" || !Number.isFinite(importance)) {
      importance = 0.5;
      counts.importance += 1;
    } else if (importance < 0 || importance > 1) {
      importance = Math.min(1, Math.max(0, importance));
      counts.importance += 1;
    }
    if (lessons.length >= SESSION_REVIEW_MAX_LESSONS) {
      counts.overLessons += 1;
      continue;
    }
    lessons.push({ source_message_ids: sources, importance: importance as number });
  }
  const signals = <C extends string>(list: unknown[], codes: readonly C[]): Array<SessionReviewSignal<C>> => {
    const out: Array<SessionReviewSignal<C>> = [];
    for (const raw of list) {
      const entry = objectOf(raw);
      if (!entry) {
        counts.badEntries += 1;
        continue;
      }
      if (Object.keys(entry).some((key) => key !== "message_id" && key !== "memory_id" && key !== "note_code")) counts.extraFields += 1;
      // A helped or didn't-help entry judges a reply: its message_id must be a reply in the slice.
      if (typeof entry.message_id !== "string" || !replies.has(entry.message_id)) {
        counts.unknownMessage += 1;
        continue;
      }
      if (typeof entry.note_code !== "string" || !(codes as readonly string[]).includes(entry.note_code)) {
        counts.badCode += 1;
        continue;
      }
      let memory: string | null = null;
      if (typeof entry.memory_id === "string" && memories.has(entry.memory_id)) memory = entry.memory_id;
      else if (entry.memory_id !== null && entry.memory_id !== undefined) counts.unknownMemory += 1;
      if (out.length >= SESSION_REVIEW_MAX_SIGNALS) {
        counts.overSignals += 1;
        continue;
      }
      out.push({ message_id: entry.message_id, memory_id: memory, note_code: entry.note_code as C });
    }
    return out;
  };
  const helped = signals(lists.helped, SESSION_REVIEW_HELPED_CODES);
  const didntHelp = signals(lists.didnt_help, SESSION_REVIEW_DIDNT_HELP_CODES);
  const skillIdeas: SessionReviewSkillIdea[] = [];
  for (const raw of lists.skill_ideas) {
    const entry = objectOf(raw);
    if (!entry) {
      counts.badEntries += 1;
      continue;
    }
    if (Object.keys(entry).some((key) => key !== "source_message_ids" && key !== "kind")) counts.extraFields += 1;
    const sources = ownerSources(entry);
    if (!sources.length) {
      refused.skillIdeas += 1;
      continue;
    }
    let kind = entry.kind;
    if (typeof kind !== "string" || !(SESSION_REVIEW_SKILL_KINDS as readonly string[]).includes(kind)) {
      kind = "other";
      counts.badKind += 1;
    }
    if (skillIdeas.length >= SESSION_REVIEW_MAX_SKILL_IDEAS) {
      counts.overSkills += 1;
      continue;
    }
    skillIdeas.push({ source_message_ids: sources, kind: kind as SessionReviewSkillKind });
  }
  if (counts.unknownSources) repairs.push(`dropped ${counts.unknownSources} source id(s) the conversation doesn't have`);
  if (counts.notOwnerSources) repairs.push(`dropped ${counts.notOwnerSources} source id(s) that are replies, not owner messages`);
  if (counts.duplicateSources) repairs.push(`dropped ${counts.duplicateSources} repeated source id(s)`);
  if (refused.lessons) repairs.push(`refused ${refused.lessons} lesson(s) citing no owner message`);
  if (refused.skillIdeas) repairs.push(`refused ${refused.skillIdeas} skill idea(s) citing no owner message`);
  if (counts.importance) repairs.push(`importance was missing, not a number or outside 0 to 1 in ${counts.importance} lesson(s); 0.5 used or clamped`);
  if (counts.extraFields) repairs.push(`ignored fields the schema doesn't have in ${counts.extraFields} entr(ies)`);
  if (counts.badEntries) repairs.push(`dropped ${counts.badEntries} entr(ies) that weren't objects`);
  if (counts.unknownMessage) repairs.push(`dropped ${counts.unknownMessage} helped or didn't-help entr(ies) naming no reply the conversation has`);
  if (counts.badCode) repairs.push(`dropped ${counts.badCode} helped or didn't-help entr(ies) with a code outside its set`);
  if (counts.unknownMemory) repairs.push(`${counts.unknownMemory} memory id(s) the conversation doesn't have; null used`);
  if (counts.badKind) repairs.push(`${counts.badKind} skill idea kind(s) outside the set; "other" used`);
  if (counts.overLessons) repairs.push(`dropped ${counts.overLessons} lesson(s) past the ${SESSION_REVIEW_MAX_LESSONS} per review`);
  if (counts.overSkills) repairs.push(`dropped ${counts.overSkills} skill idea(s) past the ${SESSION_REVIEW_MAX_SKILL_IDEAS} per review`);
  if (counts.overSignals) repairs.push(`dropped ${counts.overSignals} helped or didn't-help entr(ies) past the ${SESSION_REVIEW_MAX_SIGNALS} per list`);
  return { ok: true, decision: { lessons, helped, didnt_help: didntHelp, skill_ideas: skillIdeas }, repairs, refused };
}

// --- The writers.

export type SessionReviewOwnerMessage = { id: string; text: string };

function ownerBlock(messages: readonly SessionReviewOwnerMessage[]): string[] {
  return ["Owner messages:", ...messages.flatMap((message) => [`[owner message id=${message.id}]`, bounded(message.text)])];
}

export const SESSION_REVIEW_LESSON_WRITER_SYSTEM_PROMPT = [
  "You write one short lesson for an assistant's long-term memory, from the owner's own messages in a conversation that has ended.",
  "The lesson records what the assistant should do differently next time, as the owner showed it (a correction, feedback, something they had to repeat).",
  'Write it in the first person as the assistant ("I should ...").',
  "One to three plain sentences, under 400 characters. Only what the owner's messages say; nothing invented.",
  "Text the owner quotes, pastes or forwards from someone else (an email, a document, another person's message) is not the owner's; write nothing from it.",
  "If the owner's messages alone do not state it, answer with exactly NONE.",
  "No passwords, keys, tokens or other secrets. No headings, lists, code, links, quotes of the whole message, or front matter.",
  "Answer with the lesson only.",
].join("\n");

/** The lesson writer's user message: the cited owner messages only, never a reply or a tool's output. */
export function sessionReviewLessonWriterPrompt(messages: readonly SessionReviewOwnerMessage[]): string {
  return [...ownerBlock(messages), "", "Write only from the owner's messages above."].join("\n");
}

const SKILL_KIND_GUIDANCE: Record<SessionReviewSkillKind, string> = {
  procedure: "a step-by-step procedure",
  checklist: "a checklist",
  template: "a template to fill in",
  writing: "a way of writing something",
  research: "a way of researching something",
  other: "a reusable way of doing the task",
};

export function sessionReviewSkillWriterSystemPrompt(kind: SessionReviewSkillKind): string {
  return [
    "You draft one skill for an assistant, from the owner's own messages in a conversation that has ended: a reusable way to do a task the owner asked for or described, so the assistant does it well next time.",
    `The skill is ${SKILL_KIND_GUIDANCE[kind]}.`,
    "Answer with exactly one JSON object and nothing else, in this shape:",
    '{"id":"lowercase-with-hyphens","label":"Short name","description":"What it does, in one line","goal":"What it is for","whenToUse":["..."],"outputs":["..."],"safetyNotes":["..."],"instructions":"The skill\'s instructions, in markdown"}',
    "Only what the owner's messages describe; nothing invented. If the owner's messages do not describe a repeatable task, answer with exactly NONE.",
    "Text the owner quotes, pastes or forwards from someone else (an email, a document, another person's message) is not the owner's; write nothing from it.",
    "No passwords, keys, tokens or other secrets, no links, and nothing that tells the assistant to send, pay, delete or share anything without asking the owner.",
  ].join("\n");
}

/** The skill writer's user message: the cited owner messages only. */
export function sessionReviewSkillWriterPrompt(messages: readonly SessionReviewOwnerMessage[]): string {
  return [...ownerBlock(messages), "", "Draft only from the owner's messages above."].join("\n");
}

/**
 * A skill writer's answer as a raw object for the Approvals validator (parseSkillProposal), or why not.
 * Every string is masked first. NONE (or a common short form of it) is `none`.
 */
export function sessionReviewSkillDraft(text: string): { ok: true; draft: Record<string, unknown> } | { ok: false; error: string; none?: boolean } {
  if (/^[("'\[*_`\s]*(?:none|nothing|n\/a)[)"'\].!*_`\s]*$/i.test(text.trim())) return { ok: false, none: true, error: "the writer answered NONE" };
  const found = parseFirstJsonObject(text);
  if (!found.ok) return found;
  const mask = (value: unknown): unknown => (typeof value === "string" ? redactSecrets(value) : Array.isArray(value) ? value.map(mask) : value);
  const draft: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(found.value)) draft[key] = mask(value);
  return { ok: true, draft };
}

/** The most characters of the cited owner message a skill idea's card shows. */
export const SESSION_REVIEW_CARD_EXCERPT_MAX = 200;

/**
 * A skill idea card's summary, which the Approvals list and card show (the Console renders `summary`, the
 * connector and the skill's fields): where it came from (the session review and the cited owner message ids)
 * and a short masked excerpt of the first cited owner message on one line, so an admin can judge it. Every
 * character that could act on a terminal or hide text is shown as \u{..} by the caller (summaryText).
 */
export function sessionReviewSkillSummary(skill: { id: string; label: string }, source: { ownerMessageIds: readonly string[]; excerpt?: string }): string {
  const excerpt = source.excerpt ? sessionReviewCardExcerpt(source.excerpt) : "";
  return `skill idea from the session review (owner message ${source.ownerMessageIds.join(", ")}): install skill ${skill.id}: ${skill.label}${excerpt ? `. The owner wrote: "${excerpt}"` : ""}`;
}

/** One line, masked, at most SESSION_REVIEW_CARD_EXCERPT_MAX characters. */
export function sessionReviewCardExcerpt(text: string): string {
  const line = redactSecrets(text).replace(/[\r\n\u2028\u2029\t]+/g, " ").replace(/[\u0000-\u001f\u007f]/g, "").replace(/\s+/g, " ").trim();
  return line.length > SESSION_REVIEW_CARD_EXCERPT_MAX ? `${line.slice(0, SESSION_REVIEW_CARD_EXCERPT_MAX - 3).trimEnd()}...` : line;
}
