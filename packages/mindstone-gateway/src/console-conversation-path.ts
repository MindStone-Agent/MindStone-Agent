/**
 * The path of a Console conversation as the gateway last answered it (#210).
 *
 * A client that keeps the conversation itself (the Console) sends it whole on
 * every turn. When the user regenerates a reply or edits an earlier message,
 * the next request holds fewer turns than the agent's session does, and the
 * session has to go back to where the request's conversation ends.
 *
 * Knowing that turns were taken back needs more than the user's messages: a
 * client that trims a long conversation, or sends only its newest message,
 * also sends fewer. So the gateway keeps, for each conversation, exactly what
 * it last answered: every user message and every reply, in order, as hashes.
 * Turns were taken back only when a request's history is that path's exact
 * start, replies included, and stops short of its end. A trimmed window isn't
 * that, since it starts somewhere else, unless every turn reads the same; and
 * then the session, which must hold exactly the path's user messages, decides.
 * A turn that was asked and not answered is recorded with an empty reply.
 *
 * Kept in `<dataDir>/console/paths/<hash of the session key>.json` (0600).
 * Only hashes are stored: the text is in the transcript. Since the working note (#201), each user message
 * also carries its gateway transcript entry id where it is known, so a rewind can say exactly which
 * entries it took back; a path written before that has no ids.
 */
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

export type ConversationPathEntry = { role: "user" | "assistant"; hash: string; /** A user message's gateway transcript entry id, when known. */ entryId?: string };

/** The most entries kept for one conversation; a longer one keeps its newest part and is then never matched from its start. */
const MAX_PATH_ENTRIES = 4000;

/**
 * What an attachment reads as in a message's stored text (#278, #228). They live here so the
 * conversation's path and the session hash a message the same way.
 *
 * An image is stored as IMAGE_ATTACHED_NOTE. What the model is told about it is decided per turn
 * (turn-images.ts): the image itself, a vision model's description, or why it can't be seen. Every
 * form starts with "[An image was attached here" and holds no other bracket, so all compare alike.
 * IMAGE_NOT_READ_NOTE is how transcripts written before #228 stored an image.
 */
export const IMAGE_ATTACHED_NOTE = "[An image was attached here.]";
export const IMAGE_NOT_READ_NOTE = "[An image was attached here. This MindStone gateway doesn't read images yet, so what it shows is unknown.]";
export const ATTACHMENT_NOT_READ_NOTE = "[A file was attached here. This MindStone gateway doesn't read attached files yet, so what it holds is unknown.]";
/** Any form of the image note: the stored one, the one written before #228, and each one a turn sends. */
export const IMAGE_NOTE_PATTERN = /\[An image was attached here[^[\]]*\]/g;
/**
 * What Pi adds to a user message's text when it is given images (agent-session `_normalizePromptImages`):
 * `[Image: original WxH, displayed at …]` for an image it resized (over 2000 px a side, or too large),
 * `[Image omitted: …]` for one it could not use. The session holds the message with them; the client
 * never sent them.
 */
export const PI_IMAGE_HINT_PATTERN = /\[Image(?: omitted)?: [^[\]]*\]/g;

/**
 * A message's text as it is compared: without the attachment notes, trimmed. A client may send a
 * message with its attachment once and without it later (the Console sends an earlier image turn
 * as its text alone), and the session holds what the model was told about an image and Pi's own
 * notes on the images it was given, so a message must compare the same either way.
 */
export function comparableText(text: string): string {
  return text.replace(IMAGE_NOTE_PATTERN, "").replace(PI_IMAGE_HINT_PATTERN, "").split(ATTACHMENT_NOT_READ_NOTE).join("").trim();
}

/** What stands for a message: a sha256 of its comparable text (no attachment notes, trimmed). */
export function conversationTextHash(text: string): string {
  return createHash("sha256").update(comparableText(text)).digest("hex");
}

export function conversationPathFile(dataDir: string, sessionKey: string): string {
  return `${dataDir}/console/paths/${createHash("sha256").update(sessionKey).digest("hex").slice(0, 40)}.json`;
}

function isEntry(value: unknown): value is ConversationPathEntry {
  const entry = value as ConversationPathEntry | null;
  return typeof entry === "object" && entry !== null && (entry.role === "user" || entry.role === "assistant") && typeof entry.hash === "string" && /^[0-9a-f]{64}$/.test(entry.hash)
    && (entry.entryId === undefined || (typeof entry.entryId === "string" && entry.entryId.length > 0 && entry.entryId.length <= 200));
}

/** The stored path; undefined when there is none or it can't be read (then nothing is ever taken back). */
export function readConversationPath(dataDir: string, sessionKey: string): ConversationPathEntry[] | undefined {
  const file = conversationPathFile(dataDir, sessionKey);
  if (!existsSync(file)) return undefined;
  try {
    const parsed = JSON.parse(readFileSync(file, "utf-8")) as { sessionKey?: unknown; complete?: unknown; path?: unknown };
    if (parsed.sessionKey !== sessionKey || parsed.complete !== true || !Array.isArray(parsed.path) || !parsed.path.every(isEntry)) return undefined;
    return parsed.path;
  } catch {
    return undefined;
  }
}

/** Records the path the gateway just answered. A path cut to its newest part is marked, and is not matched again. */
export function writeConversationPath(dataDir: string, sessionKey: string, path: readonly ConversationPathEntry[]): void {
  const file = conversationPathFile(dataDir, sessionKey);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.tmp`;
  const complete = path.length <= MAX_PATH_ENTRIES;
  try {
    writeFileSync(temp, `${JSON.stringify({ sessionKey, complete, path: complete ? path : path.slice(-MAX_PATH_ENTRIES) })}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, file);
  } catch (error) {
    try { unlinkSync(temp); } catch { /* nothing to remove */ }
    throw error;
  }
}

/**
 * A request's messages as path entries. System and developer messages are not
 * part of the path. Undefined when a message has another role (a tool
 * message, say): such a history is never compared.
 */
export function conversationEntries(
  records: ReadonlyArray<Record<string, unknown>>,
  textOf: (content: unknown) => string | undefined,
): ConversationPathEntry[] | undefined {
  const entries: ConversationPathEntry[] = [];
  for (const record of records) {
    const role = record.role;
    if (role === "system" || role === "developer") continue;
    if (role !== "user" && role !== "assistant" && role !== undefined) return undefined;
    entries.push({ role: role === "assistant" ? "assistant" : "user", hash: conversationTextHash(textOf(record.content) ?? "") });
  }
  return entries;
}

/**
 * The user messages of a conversation that stay and the ones that were taken back, as hashes, oldest first.
 * `droppedEntryIds`: the taken-back messages' transcript entry ids, in the same order, given only when the
 * stored path has an id for every one of them.
 */
export type TurnsTakenBack = { kept: string[]; dropped: string[]; droppedEntryIds?: string[] };

/**
 * The user messages that stay and the ones that were taken back, or undefined
 * when none were. They were only when:
 * - the new turn is one user message;
 * - the request's history is the exact start of the stored path, replies
 *   included, ends on a reply (or is empty), and the path goes on from there
 *   with a user message;
 * - and, for an empty history:
 *   - from a caller that says its requests always hold the whole
 *     conversation (`wholeConversation`: the Console's config sends
 *     `x-mindstone-history: full`), only when it also says the new message has
 *     no parent (`firstMessage`): the first message sent again, edited (#248)
 *     or its reply regenerated. Such a caller trims a long conversation to its
 *     context budget, so a request with no history can be a large newest
 *     message sent alone, whatever its text, even the first message's (#252);
 *   - from any other caller, only when the new message is the conversation's
 *     first message again (the first reply regenerated).
 *   Any other request with no history says nothing about the session: a
 *   caller may send only its newest message, or a summary in place of the
 *   history. The length of the stored path does not settle it either: a
 *   caller that sent three turns and then a summary looks the same.
 *
 * This is the first of two checks. `stored` is only what the last request
 * held, so a caller that never sends its history can still match it by saying
 * the same thing twice. The session is the second check: it moves only if
 * every user message it holds is in `kept` and `dropped`, in that order
 * (piSessionRewindPoint). A session that holds turns this path never saw
 * stays where it is.
 */
export function turnsTakenBack(
  stored: readonly ConversationPathEntry[] | undefined,
  history: readonly ConversationPathEntry[] | undefined,
  newTurn: readonly ConversationPathEntry[] | undefined,
  options: { wholeConversation?: boolean; firstMessage?: boolean } = {},
): TurnsTakenBack | undefined {
  if (!stored || !history || !newTurn || newTurn.length !== 1 || newTurn[0]!.role !== "user") return undefined;
  if (history.length >= stored.length) return undefined;
  for (let index = 0; index < history.length; index += 1) {
    if (history[index]!.role !== stored[index]!.role || history[index]!.hash !== stored[index]!.hash) return undefined;
  }
  if (history.length > 0 && history[history.length - 1]!.role !== "assistant") return undefined;
  const next = stored[history.length]!;
  if (next.role !== "user") return undefined;
  const users = (entries: readonly ConversationPathEntry[]) => entries.filter((entry) => entry.role === "user").map((entry) => entry.hash);
  if (history.length === 0 && options.firstMessage !== true) {
    if (options.wholeConversation === true) return undefined;
    if (next.hash !== newTurn[0]!.hash) return undefined;
  }
  const droppedUsers = stored.slice(history.length).filter((entry) => entry.role === "user");
  const ids = droppedUsers.map((entry) => entry.entryId);
  return {
    kept: users(history),
    dropped: droppedUsers.map((entry) => entry.hash),
    ...(ids.length > 0 && ids.every((id): id is string => typeof id === "string") ? { droppedEntryIds: ids } : {}),
  };
}

/**
 * The path to record after a turn, with user entry ids: the history's ids are carried from the stored path
 * position by position while the two agree (role and hash), and the new turn's from the entries just stored.
 * Where neither is known, an entry has no id.
 */
export function pathWithEntryIds(
  stored: readonly ConversationPathEntry[] | undefined,
  history: readonly ConversationPathEntry[],
  newTurn: readonly ConversationPathEntry[],
  newTurnUserIds: readonly (string | undefined)[],
): ConversationPathEntry[] {
  const out: ConversationPathEntry[] = [];
  let agree = Boolean(stored);
  history.forEach((entry, index) => {
    const prior = stored?.[index];
    if (!prior || prior.role !== entry.role || prior.hash !== entry.hash) agree = false;
    out.push(agree && entry.role === "user" && prior?.entryId ? { ...entry, entryId: prior.entryId } : { role: entry.role, hash: entry.hash });
  });
  let userIndex = 0;
  for (const entry of newTurn) {
    if (entry.role === "user") {
      const id = newTurnUserIds[userIndex];
      userIndex += 1;
      out.push(id ? { ...entry, entryId: id } : { role: entry.role, hash: entry.hash });
    } else {
      out.push({ role: entry.role, hash: entry.hash });
    }
  }
  return out;
}
