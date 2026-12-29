import { createHmac, randomBytes } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { agentDataDir } from "../paths/agent.js";
import type { ClassificationPolicy } from "./config.js";
import { levelRank, maxLevel } from "./levels.js";

/**
 * The conversation's high-water level (#324 PR 2, DATA_CLASSIFICATION_DESIGN.md §3.3): a small file
 * per session under `<dataDir>/classification/sessions/`, named by the conversation's HMAC. It holds
 * levels, detector categories, hashes of the user messages that raised it and when; never text.
 *
 * On `pi-session`, Pi sends the whole session every turn, so once a conversation holds content at a
 * level, every later turn carries it. Each raise records the raising user message's
 * `piSessionUserTextHash`; a rewind that settles (an edit or a regenerate) drops the raises of the
 * messages it took back. A rewind that is undone changes nothing, because nothing was lowered.
 */

export type ConversationRaise = {
  level: string;
  reasons: string[];
  /** The raising turn's user message, as piSessionUserTextHash. None: never lowered by a rewind. */
  userTextHash?: string;
  /** The run that raised it, so a rewind settling in that same run keeps its own raise. */
  runId?: string;
  at: string;
};

export type ConversationSidecar = {
  schema: 1;
  /** The session's key: not content, and the transcript file is named from it too. Needed to reset it. */
  sessionKey: string;
  conversation: string;
  /** The surface that raised it (a connector's `connector:<id>`), and for a connector the session key before any reset rotated it. */
  surface?: string;
  rotationBase?: string;
  raises: ConversationRaise[];
  updatedAt: string;
};

type Options = { paths?: MindStoneRuntimePaths };

const MAX_RAISES = 200;

function classificationDir(options: Options): string {
  return join(agentDataDir(options.paths ?? runtimePathsFromEnv()), "classification");
}

function writePrivate(path: string, text: string): void {
  const temp = `${path}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, text, { mode: 0o600 });
  renameSync(temp, path);
  chmodSync(path, 0o600);
}

function ensureDir(path: string): void {
  mkdirSync(path, { recursive: true, mode: 0o700 });
}

/**
 * The per-install key the conversation id is an HMAC with (§6.1): 32 random bytes, made on first use,
 * mode 0600. Read as text, never loaded as code, and never printed.
 */
function installKey(options: Options): Buffer {
  const dir = classificationDir(options);
  ensureDir(dir);
  const path = join(dir, "conversation.key");
  if (!existsSync(path)) {
    try {
      writeFileSync(path, randomBytes(32).toString("hex"), { mode: 0o600, flag: "wx" });
    } catch (error) {
      // Another writer made it first: use theirs.
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
    }
  }
  const text = readFileSync(path, "utf8").trim();
  if (!/^[0-9a-f]{64}$/.test(text)) throw new Error("the classification conversation key is damaged");
  return Buffer.from(text, "hex");
}

/** The conversation's id in events and sidecars (§6.1): an HMAC of the session key, stable per install, that opens nothing. */
export function conversationHmac(sessionKey: string, options: Options = {}): string {
  return createHmac("sha256", installKey(options)).update(sessionKey, "utf8").digest("hex").slice(0, 32);
}

function sidecarPath(conversation: string, options: Options): string {
  return join(classificationDir(options), "sessions", `${conversation}.json`);
}

function parseSidecar(text: string): ConversationSidecar | undefined {
  try {
    const parsed = JSON.parse(text) as Partial<ConversationSidecar>;
    if (parsed.schema !== 1 || typeof parsed.sessionKey !== "string" || !Array.isArray(parsed.raises)) return undefined;
    const raises = parsed.raises.filter((raise): raise is ConversationRaise => typeof raise === "object" && raise !== null && typeof (raise as ConversationRaise).level === "string");
    // A raise that can't be read makes the whole record unreadable (the top level), never a lower one.
    if (raises.length !== parsed.raises.length) return undefined;
    return { ...(parsed as ConversationSidecar), raises };
  } catch {
    return undefined;
  }
}

/** The sidecar by conversation id, if one exists. A damaged file reads as missing. */
export function readSidecarByConversation(conversation: string, options: Options = {}): ConversationSidecar | undefined {
  if (!/^[0-9a-f]{32}$/.test(conversation)) return undefined;
  const path = sidecarPath(conversation, options);
  if (!existsSync(path)) return undefined;
  return parseSidecar(readFileSync(path, "utf8"));
}

/**
 * A session's sidecar. A file that exists but can't be read counts as the top level (with the
 * policy): losing the record must never lower a conversation.
 */
export function readConversationSidecar(sessionKey: string, options: Options = {}): { sidecar?: ConversationSidecar; damaged: boolean } {
  const path = sidecarPath(conversationHmac(sessionKey, options), options);
  if (!existsSync(path)) return { damaged: false };
  const sidecar = parseSidecar(readFileSync(path, "utf8"));
  if (!sidecar || sidecar.sessionKey !== sessionKey) return { damaged: true };
  return { sidecar, damaged: false };
}

/** The conversation's level from its raises, leaving out those a rewind would take back (§3.3). */
export function sidecarLevel(
  policy: ClassificationPolicy,
  read: { sidecar?: ConversationSidecar; damaged: boolean },
  rewind?: { takenBack: readonly string[]; kept: readonly string[] },
): { level: string; reasons: string[] } | undefined {
  if (read.damaged) return { level: policy.order.top, reasons: [] };
  if (!read.sidecar || read.sidecar.raises.length === 0) return undefined;
  const dropped = rewind ? new Set(rewind.takenBack.filter((hash) => !rewind.kept.includes(hash))) : new Set<string>();
  const kept = read.sidecar.raises.filter((raise) => !(raise.userTextHash && dropped.has(raise.userTextHash)));
  if (kept.length === 0) return undefined;
  return {
    level: maxLevel(policy.order, kept.map((raise) => raise.level), policy.defaultLevel),
    reasons: [...new Set(kept.flatMap((raise) => raise.reasons))],
  };
}

/**
 * Records a turn's level against its conversation, when it is above `defaultLevel` (a conversation at
 * the default needs no file, unless it is a connector's: then the file is written with no raise, so a
 * reset can find the conversation even when its turns were refused). Oldest raises past the cap fold
 * into one that no rewind lowers. `durableOnly` (the working note's edit, #782): only a raise with no
 * message hash and no run id counts as already holding the level, since a turn's run-tied raise can
 * still be dropped when that turn is refused (dropConversationRaise).
 */
export function raiseConversationLevel(
  policy: ClassificationPolicy,
  input: { sessionKey: string; level: string; reasons: readonly string[]; userTextHash?: string; runId?: string; surface?: string; rotationBase?: string; durableOnly?: boolean },
  options: Options = {},
): void {
  let above = levelRank(policy.order, input.level) > levelRank(policy.order, policy.defaultLevel);
  const read: { sidecar?: ConversationSidecar; damaged: boolean } = above || input.rotationBase ? readConversationSidecar(input.sessionKey, options) : { damaged: false };
  // A raise no rewind lowers (no message hash) at or above this level already holds it: nothing to add. With
  // durableOnly, a raise tied to a run doesn't count, since that run's drop could remove it.
  if (above && !input.userTextHash && read.sidecar?.raises.some((raise) => !raise.userTextHash && (!input.durableOnly || !raise.runId) && levelRank(policy.order, raise.level) >= levelRank(policy.order, input.level))) above = false;
  if (!above && (!input.rotationBase || (read.sidecar?.rotationBase === input.rotationBase && !read.damaged))) return;
  const conversation = conversationHmac(input.sessionKey, options);
  const now = new Date().toISOString();
  const raises = [...(read.sidecar?.raises ?? [])];
  // A damaged record is replaced by one that keeps the top level.
  if (read.damaged) raises.push({ level: policy.order.top, reasons: [], at: now });
  if (above) raises.push({ level: policy.order.levels[levelRank(policy.order, input.level)]!.id, reasons: [...new Set(input.reasons)], ...(input.userTextHash ? { userTextHash: input.userTextHash } : {}), ...(input.runId ? { runId: input.runId } : {}), at: now });
  let kept = raises;
  if (raises.length > MAX_RAISES) {
    const fold = raises.slice(0, raises.length - MAX_RAISES + 1);
    kept = [{ level: maxLevel(policy.order, fold.map((raise) => raise.level), policy.defaultLevel), reasons: [...new Set(fold.flatMap((raise) => raise.reasons))], at: now }, ...raises.slice(raises.length - MAX_RAISES + 1)];
  }
  const sidecar: ConversationSidecar = {
    schema: 1,
    sessionKey: input.sessionKey,
    conversation,
    ...(input.surface ?? read.sidecar?.surface ? { surface: input.surface ?? read.sidecar?.surface } : {}),
    ...(input.rotationBase ?? read.sidecar?.rotationBase ? { rotationBase: input.rotationBase ?? read.sidecar?.rotationBase } : {}),
    raises: kept,
    updatedAt: now,
  };
  ensureDir(join(classificationDir(options), "sessions"));
  writePrivate(sidecarPath(conversation, options), `${JSON.stringify(sidecar, null, 2)}\n`);
}

/**
 * A rewind settled (§3.3): the raises of the user messages it took back go, apart from the run's own
 * (a regenerate raises again for the same text in the run that settles). A hash that is also among
 * the kept messages stays: the same text is still in the conversation.
 */
export function lowerConversationLevelForRewind(
  input: { sessionKey: string; takenBack: readonly string[]; kept: readonly string[]; runId?: string },
  options: Options = {},
): number {
  const read = readConversationSidecar(input.sessionKey, options);
  if (!read.sidecar) return 0;
  const dropped = new Set(input.takenBack.filter((hash) => !input.kept.includes(hash)));
  const raises = read.sidecar.raises.filter((raise) => !(raise.userTextHash && dropped.has(raise.userTextHash) && (!input.runId || raise.runId !== input.runId)));
  const removed = read.sidecar.raises.length - raises.length;
  if (removed === 0) return 0;
  writePrivate(sidecarPath(read.sidecar.conversation, options), `${JSON.stringify({ ...read.sidecar, raises, updatedAt: new Date().toISOString() }, null, 2)}\n`);
  return removed;
}

/** Drops the raise a turn made when the turn was then not sent after all (refused by the last check). */
export function dropConversationRaise(input: { sessionKey: string; runId: string }, options: Options = {}): number {
  const read = readConversationSidecar(input.sessionKey, options);
  if (!read.sidecar) return 0;
  const raises = read.sidecar.raises.filter((raise) => raise.runId !== input.runId);
  const removed = read.sidecar.raises.length - raises.length;
  if (removed === 0) return 0;
  writePrivate(sidecarPath(read.sidecar.conversation, options), `${JSON.stringify({ ...read.sidecar, raises, updatedAt: new Date().toISOString() }, null, 2)}\n`);
  return removed;
}

type Rotations = { schema: 1; sessions: Record<string, number> };

function rotationsPath(options: Options): string {
  return join(classificationDir(options), "rotations.json");
}

function readRotations(options: Options): Rotations {
  const path = rotationsPath(options);
  if (!existsSync(path)) return { schema: 1, sessions: {} };
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8")) as Partial<Rotations>;
    if (parsed.schema === 1 && typeof parsed.sessions === "object" && parsed.sessions !== null) return { schema: 1, sessions: parsed.sessions as Record<string, number> };
  } catch {
    // Falls through.
  }
  throw new Error("the classification session rotations file is damaged");
}

/**
 * The session a connector conversation uses now: its own key, or after a level reset a fresh one
 * (`<key>:reset-<n>`), so the old history is never sent again (§3.3). A damaged rotations file throws:
 * falling back to the old session would send the history a reset took away.
 */
export function rotatedSessionKey(baseSessionKey: string, options: Options = {}): string {
  const generation = readRotations(options).sessions[baseSessionKey];
  return typeof generation === "number" && Number.isInteger(generation) && generation > 0 ? `${baseSessionKey}:reset-${generation}` : baseSessionKey;
}

/** Moves a connector conversation to a fresh session (§3.3). Returns the new session key. */
export function rotateConnectorSession(baseSessionKey: string, options: Options = {}): { sessionKey: string; generation: number } {
  const rotations = readRotations(options);
  const generation = (Number.isInteger(rotations.sessions[baseSessionKey]) ? rotations.sessions[baseSessionKey]! : 0) + 1;
  rotations.sessions[baseSessionKey] = generation;
  ensureDir(classificationDir(options));
  writePrivate(rotationsPath(options), `${JSON.stringify(rotations, null, 2)}\n`);
  return { sessionKey: `${baseSessionKey}:reset-${generation}`, generation };
}

/** Every readable sidecar (for doctor and tests): levels and ids only. */
export function listConversationSidecars(options: Options = {}): ConversationSidecar[] {
  const dir = join(classificationDir(options), "sessions");
  if (!existsSync(dir)) return [];
  return readdirSync(dir)
    .filter((name) => /^[0-9a-f]{32}\.json$/.test(name))
    .map((name) => parseSidecar(readFileSync(join(dir, name), "utf8")))
    .filter((sidecar): sidecar is ConversationSidecar => Boolean(sidecar));
}

type ContentIndex = { schema: 1; levels: Record<string, string> };

const CONTENT_INDEX_MAX = 5000;

function contentIndexPath(userKey: string, options: Options): string {
  return join(classificationDir(options), "content", `${createHmac("sha256", installKey(options)).update(`user:${userKey}`, "utf8").digest("hex").slice(0, 32)}.json`);
}

/** A text hash as stored: keyed with the install key, so a short message (a lone card number) can't be recovered by hashing guesses. */
function keyedContentHash(hash: string, options: Options): string {
  return createHmac("sha256", installKey(options)).update(`content:${hash}`, "utf8").digest("hex").slice(0, 40);
}

function readContentIndex(path: string): ContentIndex {
  if (!existsSync(path)) return { schema: 1, levels: {} };
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8")) as Partial<ContentIndex>;
    if (parsed.schema === 1 && parsed.levels && typeof parsed.levels === "object") return { schema: 1, levels: parsed.levels as Record<string, string> };
  } catch {
    // Falls through.
  }
  // A damaged index answers "the top level" for everything (lookupContentLevel), never a lower one.
  throw new Error("the classification content index is damaged");
}

/**
 * Remembers the level of labelled text above `defaultLevel`, by its hash, per user (§3.4 M6/M7): a
 * client that sends an old conversation's messages under a fresh session key (a title, a summary)
 * still gets them judged at the level they were stored at. Keyed hashes and level ids only, never text;
 * the newest 5,000 per user are kept. Writes aren't locked: two turns at once can lose an entry, which
 * only matters if both are then summarised under a fresh session key.
 */
export function recordContentLevels(policy: ClassificationPolicy, userKey: string, items: readonly { hash: string; level: string }[], options: Options = {}): void {
  const above = items.filter((item) => /^[0-9a-f]{16,128}$/.test(item.hash) && levelRank(policy.order, item.level) > levelRank(policy.order, policy.defaultLevel));
  if (above.length === 0) return;
  const path = contentIndexPath(userKey, options);
  let index: ContentIndex;
  try {
    index = readContentIndex(path);
  } catch {
    index = { schema: 1, levels: {} };
  }
  for (const item of above) {
    const key = keyedContentHash(item.hash, options);
    const previous = index.levels[key];
    delete index.levels[key];
    index.levels[key] = previous && levelRank(policy.order, previous) > levelRank(policy.order, item.level) ? previous : item.level;
  }
  const keys = Object.keys(index.levels);
  if (keys.length > CONTENT_INDEX_MAX) for (const key of keys.slice(0, keys.length - CONTENT_INDEX_MAX)) delete index.levels[key];
  ensureDir(join(classificationDir(options), "content"));
  writePrivate(path, `${JSON.stringify(index)}\n`);
}

/** The highest level stored for any of these hashes, or undefined; a damaged index counts as the top level. */
export function lookupContentLevel(policy: ClassificationPolicy, userKey: string, hashes: readonly string[], options: Options = {}): string | undefined {
  let index: ContentIndex;
  try {
    index = readContentIndex(contentIndexPath(userKey, options));
  } catch {
    return policy.order.top;
  }
  const found = hashes.map((hash) => index.levels[keyedContentHash(hash, options)]).filter((level): level is string => typeof level === "string");
  return found.length ? maxLevel(policy.order, found, policy.defaultLevel) : undefined;
}
