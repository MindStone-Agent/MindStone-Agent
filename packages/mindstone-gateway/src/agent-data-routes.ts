/**
 * An agent's own data outside the turn (#531; MULTI_USER_AGENTS_DESIGN.md §4.1, §4.4): the route bodies, each written
 * once and mounted on the admin routes (the default store), under `/user/agents/<ua-id>/…` (the caller's own User
 * agent), or both. The classification reset (#491) is mounted under `/user/agents` only.
 *
 * - Every body here takes an AgentDataStore: the store the gateway's one sink (agentDataStore, in index.ts) resolved
 *   for this request, after the turn's owner check. No body resolves a store, names a session key from the request on
 *   the owner mount, or reads any path but the store's (`store.paths`).
 * - The guard in scripts/smoke-agent-data-routes.sh (check S) scans packages/mindstone-gateway/src and its
 *   subfolders, test files included. It's a tripwire for the common way a new reader would be added, not a
 *   proof that every reader goes through the sink: isolation rests on the sink and the owner check.
 * - An AgentDataStore is built only by the sink: its brand is a symbol this module declares and never exports. The
 *   guard's cast check counts `as AgentDataStore`, `as unknown as AgentDataStore` and `as any` in files that name the
 *   type (one, in the sink); other ways of forging the type are outside what it sees.
 * - Each body answers with a status and a body; the mount sends it.
 */
import {
  ExperientialStoreError,
  INSTALL_OWNER_KEY,
  LEARNED_LIST_MAX_LIMIT,
  MEMORY_IMPORTANCE_BY_LEVEL,
  MEMORY_TOOL_FOUND_EVENT,
  WORKING_NOTE_CLASSES,
  WORKING_NOTE_EXPIRY_MS,
  WORKING_NOTE_ITEM_MAX_CHARS,
  WORKING_NOTE_MAX_CHARS,
  WORKING_NOTE_MAX_ITEMS,
  adminMayManageMemory,
  clearTodo,
  isHalfLifeDays,
  isLearnedMemoryFileId,
  labelEntry,
  learnedMemoryOwnerKey,
  levelRank,
  listLearnedMemories,
  maxLevel,
  mayWeighMemory,
  peekWorkingNote,
  raiseConversationLevel,
  readExperientialFields,
  readLastRecalled,
  readTranscriptEntries,
  readWorkingNote,
  recentWeightChanges,
  recordOwnerFeedback,
  renderWorkingNote,
  resolveWeightableMemories,
  restoreLearnedMemory,
  rotateConnectorSession,
  rotatedSessionKey,
  setMemoryWeightSettings,
  todoSettings,
  undoLearnedMemory,
  weightingCallerKey,
  weightingConversationKey,
  workingNoteItemId,
  workingNoteLineUncut,
  writeWorkingNote,
  type AgentPaths,
  type LoadedClassificationPolicy,
  type MindStoneConfig,
  type TranscriptEntry,
  type UserAgentRecord,
  type WeightableMemory,
  type WorkingNoteClass,
  type WorkingNoteItem,
  type WorkingNoteState,
} from "@mindstone-agent/core";
import { todoForConsole } from "./todo-tool.js";
import { refusalCode } from "./api-error-codes.js";

declare const agentDataStoreBrand: unique symbol;

/** The store a route acts on, as the sink resolved it for this caller. */
export type AgentDataStore = {
  readonly [agentDataStoreBrand]: true;
  /** Every read and write of the route goes to these paths. */
  readonly paths: AgentPaths;
  readonly agentId: string;
  readonly store: "default" | "user";
  /** A User agent's record (the user store only). */
  readonly record?: UserAgentRecord;
  /**
   * The session key of one of the caller's conversations in this store, built the way the turn builds it: for a User
   * agent `user:<user part>:<agent id>:<conversation part>`, for the default store today's Console key for this caller.
   * Never a key from the request.
   */
  readonly sessionKeyFor: (conversationId: string) => string;
};

/**
 * A body's answer: its status and body, and the audit event it calls for (without who asked: each mount adds that and
 * writes it its own way). `sent`: the body was already answered (a request body that didn't read), nothing to send.
 */
export type RouteAnswer = { status: number; body: unknown; audit?: Record<string, unknown>; sent?: true };

/** A conversation id from a path segment: decoded, one line of at most 256 characters; undefined otherwise. */
export function conversationIdOf(segment: string): string | undefined {
  let decoded: string;
  try {
    decoded = decodeURIComponent(segment);
  } catch {
    return undefined;
  }
  return /^[^\u0000-\u001F\u007F]{1,256}$/.test(decoded) ? decoded : undefined;
}

const NO_PLAN = { ok: false, error: "no plan for that conversation", code: "plan_not_found" } as const;

/** The plan's key can't be worked out (the rotations record can't be read): a 503, audited, never the old key's plan. */
const PLAN_UNREADABLE: RouteAnswer = { status: 503, body: { ok: false, error: "the plan could not be read", code: "plan_unreadable" }, audit: { action: "refused", status: 503, reason: "unreadable", target: "plan" } };

/**
 * A conversation's plan (#342 item 3): GET shows it, DELETE clears it. `hold` keeps the store from being removed while
 * the plan is cleared (false: the store is gone, and the answer is `unavailable`). The plan is read and cleared under the
 * key the conversation's turns run under (conversationTurnKey), so after a reset the route shows and clears the plan the
 * next turn reads; a rotations record that can't be read is a 503 (after the method and the tool's switch are checked),
 * never the old key's plan.
 */
export function planAnswer(store: AgentDataStore, input: { method: string | undefined; conversationId: string; config: MindStoneConfig | undefined; classification: LoadedClassificationPolicy; hold: () => boolean; unavailable: unknown }): RouteAnswer {
  const turnKey = (): string | undefined => {
    try {
      return conversationTurnKey(store.sessionKeyFor(input.conversationId), input.classification, store.paths);
    } catch {
      return undefined;
    }
  };
  if (input.method === "GET") {
    // Off (tools.todo.enabled false), no plan is shown, as none is placed in a prompt.
    if (!todoSettings(input.config).enabled) return { status: 404, body: NO_PLAN };
    const sessionKey = turnKey();
    if (sessionKey === undefined) return PLAN_UNREADABLE;
    const plan = todoForConsole(input.config, sessionKey, store.paths);
    if (!plan.exists || plan.corrupt || plan.items.length === 0) return { status: 404, body: NO_PLAN };
    return { status: 200, body: { ok: true, items: plan.items, counts: plan.counts, ...(plan.updatedAt ? { updatedAt: plan.updatedAt } : {}) } };
  }
  if (input.method === "DELETE") {
    if (!input.hold()) return { status: 404, body: input.unavailable };
    const sessionKey = turnKey();
    if (sessionKey === undefined) return PLAN_UNREADABLE;
    // Clearing always clears what there is, the tool on or off, so a Clear never looks done while a plan stays.
    // Nothing to clear (no file) is the same 404 as GET's.
    if (!clearTodo(sessionKey, store.paths)) return { status: 404, body: NO_PLAN };
    return { status: 200, body: { ok: true, cleared: true } };
  }
  return { status: 405, body: { ok: false, error: "GET or DELETE" } };
}

/**
 * A conversation's classification level reset (#531 on #491): the conversation moves to a fresh session in this store,
 * as the Admin's reset does for the connector's agent, so its earlier messages aren't sent to the model as chat history.
 * The key is the turn's, from the caller (`store.sessionKeyFor`), never one from the request. `hold` keeps the store from
 * being removed while the session moves (false: the store is gone, and the answer is `unavailable`); `withLock` is the
 * admin write lock the Admin's reset takes.
 */
export async function classificationResetAnswer(
  store: AgentDataStore,
  input: { conversationId: string; hold: () => boolean; unavailable: unknown; withLock: <T>(work: () => T | Promise<T>) => Promise<T> },
): Promise<RouteAnswer> {
  if (!input.hold()) return { status: 404, body: input.unavailable };
  const rotated = await input.withLock(() => rotateConnectorSession(store.sessionKeyFor(input.conversationId), { paths: store.paths }));
  return { status: 200, body: { ok: true, agentId: store.agentId, generation: rotated.generation } };
}

/** What the working note answer says about the install's settings (the admin route's fields, unchanged). */
export type WorkingNoteSettings = { enabled: boolean; backgroundUpdates: boolean; implicitLearning: boolean; decisionModel: Record<string, unknown> };

/**
 * The session key a conversation's turns run under now, and so the key its working note and plan are read and written
 * under: the conversation's own key, or, with classification on, after a reset the rotated one (`<key>:reset-<n>`):
 * #324's reset of a connector conversation (§3.3), or the owner's reset of their Teams conversation on a User agent
 * (#491, classificationResetAnswer). The connector turn (a linked User's Teams turn included) and a User agent's owner
 * turn (index.ts), every working-note route (the admin GET, and the owner's GET, PUT and DELETE) and both plan routes
 * (the admin and the owner's GET and DELETE, planAnswer) take the key from this function, so a route never shows or
 * edits a note or plan the turn doesn't read. A turn whose key never rotates (a Console or REST turn on the default
 * store) runs under its own key, which is what this returns for it; any surface whose key can rotate takes its key from
 * here. A rotations record that can't be read throws (the core never falls back to the old key).
 */
export function conversationTurnKey(baseSessionKey: string, classification: LoadedClassificationPolicy, paths: AgentPaths): string {
  return classification.enabled ? rotatedSessionKey(baseSessionKey, { paths }) : baseSessionKey;
}

/**
 * The working note of one conversation (#317 phase 2, PR 2; #201): its items with their citations, and how many owner
 * messages wait for the next update. Read only: a corrupt file is reported, never moved. `sessionKey` is the admin
 * route's own query on the default store, or `store.sessionKeyFor(conversation)` on the owner mount; the note is read
 * under the key the conversation's turns run under (conversationTurnKey), and `sessionKey` in the answer is that key.
 */
export function workingNoteAnswer(store: AgentDataStore, baseSessionKey: string, settings: WorkingNoteSettings, classification: LoadedClassificationPolicy): RouteAnswer {
  let peek: ReturnType<typeof peekWorkingNote>;
  let sessionKey: string;
  try {
    // The turn's key (conversationTurnKey), so the note shown is the one the next turn reads.
    sessionKey = conversationTurnKey(baseSessionKey, classification, store.paths);
    peek = peekWorkingNote(sessionKey, store.paths);
  } catch {
    return { status: 503, body: { ok: false, error: "the working note could not be read", code: "working_note_unreadable" } };
  }
  const state = peek.state;
  return {
    status: 200,
    body: {
      ok: true,
      sessionKey,
      exists: peek.exists,
      ...(peek.corrupt ? { corrupt: true } : {}),
      enabled: settings.enabled,
      backgroundUpdates: settings.backgroundUpdates,
      implicitLearning: settings.implicitLearning,
      decisionModel: settings.decisionModel,
      items: state.items,
      pending: state.pending.length,
      ...(state.updatedAt ? { updatedAt: state.updatedAt } : {}),
    },
  };
}

// --- The owner's clear and replace of a working note (#782): the owner mount only; the admin route stays read only ---

/** A refusal of an edit: a fixed message that never quotes what was sent, and an audit event with no content. */
const noteRefused = (status: number, error: string): RouteAnswer => refused(status, { error }, { reason: "invalid", target: "working_note" });
const NOTE_UNREADABLE: RouteAnswer = { status: 503, body: { ok: false, error: "the working note could not be read", code: "working_note_unreadable" }, audit: { action: "refused", status: 503, reason: "unreadable", target: "working_note" } };
/** An owner's item: as important as the agent's own saves, so the cap ages a background item out before it. */
const OWNER_ITEM_IMPORTANCE = MEMORY_IMPORTANCE_BY_LEVEL[MEMORY_IMPORTANCE_BY_LEVEL.length - 1]!;
/**
 * The note's own markers, as their exact text in any case: defense in depth behind the render (#797), which shows every
 * item's `<` as `‹` for every writer, so no item can close the block the turn's prompt places the note in.
 */
const FRAME_MARKER = /<\/?working-note/i;
const ITEM_KEYS = new Set(["id", "class", "text"]);
/**
 * An edit whose new text is above what memory keeps (`classification.memory.maxLevel`), as the chat's refusal of a message
 * puts it (core classification/ledger.ts, classificationNoticeText): fixed, naming no level and no threshold, never the text.
 */
export const WORKING_NOTE_CLASSIFIED_REFUSAL = "Not saved. An item holds data above what memory keeps, so it can't go in the working note. Edit the item to take it out.";
/**
 * An edit while classification is on but its settings don't validate: every edit is refused, as every chat message is
 * then, so it names the settings, never the content. The chat's own text for that case (core classification/ledger.ts,
 * classificationNoticeText, `invalid_config`) is a fixed line about sending messages; this is the same line for an edit.
 */
export const WORKING_NOTE_CLASSIFICATION_INVALID_REFUSAL = "Not saved. Data classification is turned on but its settings are invalid, so the working note can't be edited until an admin fixes the classification settings (`mindstone doctor` shows what is wrong and how to fix it).";
const REPLACE_SHAPE = 'send { "items": [{ "id" (optional, an item to keep), "class" ("rule", "decision", "task" or "fact"), "text" (one line) }] }';

/** The note's key for an edit: the turn's (conversationTurnKey); undefined when the rotations record can't be read. */
function editKeyFor(store: AgentDataStore, conversationId: string, classification: LoadedClassificationPolicy): string | undefined {
  try {
    return conversationTurnKey(store.sessionKeyFor(conversationId), classification, store.paths);
  } catch {
    return undefined;
  }
}

/** The note for a write: read as the turn reads it (a file that doesn't parse is set aside); undefined when it can't be read. */
function noteForWrite(store: AgentDataStore, sessionKey: string): WorkingNoteState | undefined {
  try {
    return readWorkingNote(sessionKey, store.paths);
  } catch {
    return undefined;
  }
}

/**
 * Clear a conversation's working note (#782): every item and the unread owner messages (`pending`), so the next update
 * doesn't rebuild what was just cleared and an update already running adds nothing (it drops additions whose message is
 * no longer waiting). The taken-back list stays, so a taken-back message is never read again. Holds the store while it
 * writes. Nothing to clear (no note, or no item and nothing waiting): 200 `cleared: false`, nothing written.
 */
export function workingNoteClearAnswer(store: AgentDataStore, input: { conversationId: string; classification: LoadedClassificationPolicy; hold: () => boolean; unavailable: unknown; now?: Date }): RouteAnswer {
  if (!input.hold()) return { status: 404, body: input.unavailable };
  // The turn's key (conversationTurnKey), so the clear empties the note the next turn reads.
  const noteKey = editKeyFor(store, input.conversationId, input.classification);
  if (noteKey === undefined) return NOTE_UNREADABLE;
  const note = noteForWrite(store, noteKey);
  if (!note) return NOTE_UNREADABLE;
  if (note.items.length === 0 && note.pending.length === 0) return { status: 200, body: { ok: true, cleared: false } };
  const now = input.now ?? new Date();
  writeWorkingNote({ version: 1, sessionKey: noteKey, items: [], pending: [], ...(note.retracted?.length ? { retracted: note.retracted } : {}), updatedAt: now.toISOString() }, store.paths);
  return {
    status: 200,
    body: { ok: true, cleared: true, removed: note.items.length },
    audit: { action: "working_note_cleared", conversationId: input.conversationId, removed: note.items.length, pendingDropped: note.pending.length },
  };
}

/**
 * Replace a conversation's working note with the owner's own items (#782). `body.items` is the whole new note: an item
 * sent with the id of a live item of the same class and text is kept as it is (its citations, times and expiry); every
 * other item is the owner's (`origin: "owner_edit"`, no cited message, importance 0.8, its class's expiry from now). The
 * note's limits are checked as sent and refused when over, never cut: at most WORKING_NOTE_MAX_ITEMS items, each one
 * line of at most WORKING_NOTE_ITEM_MAX_CHARS once cleaned and masked, at most WORKING_NOTE_MAX_CHARS rendered, no two
 * the same, none holding the note's exact markers. The unread owner messages and the taken-back list stay. Holds
 * the store while it writes. A refusal says what was wrong, never what was sent.
 */
export function workingNoteReplaceAnswer(store: AgentDataStore, input: { conversationId: string; body: Record<string, unknown>; classification: LoadedClassificationPolicy; hold: () => boolean; unavailable: unknown; now?: Date }): RouteAnswer {
  const { body } = input;
  const sent = body.items;
  if (Object.keys(body).some((key) => key !== "items") || !Array.isArray(sent)) return noteRefused(400, REPLACE_SHAPE);
  if (sent.some((item) => !item || typeof item !== "object" || Array.isArray(item) || Object.keys(item).some((key) => !ITEM_KEYS.has(key))
    || !(WORKING_NOTE_CLASSES as readonly unknown[]).includes((item as Record<string, unknown>).class)
    || typeof (item as Record<string, unknown>).text !== "string"
    || ((item as Record<string, unknown>).id !== undefined && (typeof (item as Record<string, unknown>).id !== "string" || ((item as Record<string, unknown>).id as string).length > 64)))) {
    return noteRefused(400, REPLACE_SHAPE);
  }
  if (sent.length === 0) return noteRefused(422, "a working note needs at least one item; to clear it, send DELETE");
  if (sent.length > WORKING_NOTE_MAX_ITEMS) return noteRefused(422, `a working note holds at most ${WORKING_NOTE_MAX_ITEMS} items`);
  const wanted: Array<{ id?: string; class: WorkingNoteClass; text: string; sent: string }> = [];
  for (const raw of sent as Array<{ id?: string; class: WorkingNoteClass; text: string }>) {
    const text = raw.text.trim();
    if (text.length > WORKING_NOTE_ITEM_MAX_CHARS) return noteRefused(422, `an item's text is at most ${WORKING_NOTE_ITEM_MAX_CHARS} characters`);
    if (FRAME_MARKER.test(text)) return noteRefused(422, "an item's text can't contain the working note's own markers (<working-note> or </working-note>)");
    const line = workingNoteLineUncut(text);
    if (!line) return noteRefused(422, "an item's text is empty once cleaned (links, code fences and words like none are taken out)");
    // Masking a secret can make a line longer: still refused when over, never cut.
    if (line.length > WORKING_NOTE_ITEM_MAX_CHARS) return noteRefused(422, `an item's text is at most ${WORKING_NOTE_ITEM_MAX_CHARS} characters once secrets are masked`);
    if (FRAME_MARKER.test(line)) return noteRefused(422, "an item's text can't contain the working note's own markers (<working-note> or </working-note>)");
    if (wanted.some((item) => item.text === line)) return noteRefused(422, "two items have the same text");
    wanted.push({ ...(raw.id !== undefined ? { id: raw.id } : {}), class: raw.class, text: line, sent: text });
  }
  const now = input.now ?? new Date();
  const ownerItem = (item: { class: WorkingNoteClass; text: string }): WorkingNoteItem => ({
    id: workingNoteItemId(),
    class: item.class,
    text: item.text,
    source_entry_ids: [],
    answer: { class: item.class, importance: OWNER_ITEM_IMPORTANCE },
    models: { decision: "owner", writer: "owner" },
    created: now.toISOString(),
    expires: new Date(now.getTime() + WORKING_NOTE_EXPIRY_MS[item.class]).toISOString(),
    origin: "owner_edit",
  });
  // The rendered size, before anything is read: a kept item has the same class and text, so the same line.
  const draft = wanted.map(ownerItem);
  if ((renderWorkingNote({ items: draft }, now) ?? "").length > WORKING_NOTE_MAX_CHARS) return noteRefused(422, `a working note is at most ${WORKING_NOTE_MAX_CHARS} characters as placed in the prompt`);
  if (!input.hold()) return { status: 404, body: input.unavailable };
  // The turn's key (conversationTurnKey), so the edit is of the note the next turn reads.
  const noteKey = editKeyFor(store, input.conversationId, input.classification);
  if (noteKey === undefined) return NOTE_UNREADABLE;
  const note = noteForWrite(store, noteKey);
  if (!note) return NOTE_UNREADABLE;
  const live = new Map(note.items.filter((item) => Date.parse(item.expires) > now.getTime()).map((item) => [item.id, item]));
  const keptIds = new Set<string>();
  const items: WorkingNoteItem[] = wanted.map((item, i) => {
    const same = item.id !== undefined ? live.get(item.id) : undefined;
    if (same && same.class === item.class && same.text === item.text && !keptIds.has(same.id)) {
      keptIds.add(same.id);
      return same;
    }
    return draft[i]!;
  });
  // Classification on but its settings invalid: every edit is refused, a removal included, naming the settings.
  if (input.classification.invalid) return refused(422, { error: WORKING_NOTE_CLASSIFICATION_INVALID_REFUSAL, code: "classification_refused" }, { reason: "classification", target: "working_note" });
  // With classification on: every item that isn't kept as it is becomes the owner's own and cites no message, so no
  // message's level backs it (a rewind of a message its text was copied from lowers that level, and no retraction
  // closes an owner's item). Its text is labeled, as sent and as stored (masking takes a credential out of the stored
  // line, so the sent text is labeled too). Above what memory keeps, the edit is refused; otherwise the conversation's
  // level is raised to it before the write, so the next turn routes on it. The raise cites no message and no run, so no
  // rewind and no refused turn's drop lowers it (durableOnly: a turn's run-tied raise at that level doesn't stand in
  // for it), and a clear leaves it.
  const { policy } = input.classification;
  if (policy.enabled) {
    const labels = wanted.filter((_, i) => items[i] === draft[i])
      .flatMap((item) => [labelEntry(policy, { text: item.sent }), labelEntry(policy, { text: item.text })])
      .filter((label) => label !== undefined);
    const level = maxLevel(policy.order, labels.map((label) => label.level), policy.defaultLevel);
    if (levelRank(policy.order, level) > levelRank(policy.order, policy.memoryMaxLevel)) {
      return refused(422, { error: WORKING_NOTE_CLASSIFIED_REFUSAL, code: "classification_refused" }, { reason: "classification", target: "working_note" });
    }
    raiseConversationLevel(policy, { sessionKey: noteKey, level, reasons: [...new Set(labels.flatMap((label) => label.reasons ?? []))], durableOnly: true }, { paths: store.paths });
  }
  // The unread owner messages, the taken-back list and the dropped count stay as they are: only the items change.
  writeWorkingNote({ ...note, items, updatedAt: now.toISOString() }, store.paths);
  const addedIds = items.filter((item) => !keptIds.has(item.id)).map((item) => item.id);
  return {
    status: 200,
    body: { ok: true, replaced: true, items, updatedAt: now.toISOString() },
    audit: { action: "working_note_replaced", conversationId: input.conversationId, kept: keptIds.size, added: addedIds.length, removed: note.items.length - keptIds.size, itemIds: addedIds },
  };
}

// --- The memory group (#317 phase 2, #188): what was learned, undo, and a memory's weights and settings ---

/** How many of a memory's latest weight changes the memory read routes show. */
const WEIGHT_CHANGES_SHOWN = 10;
/** One answer for a memory that doesn't exist and one the caller may not weight, so neither says the other exists. */
const NO_WEIGHABLE_MEMORY = "no memory you can weight has that id (it may not exist, it may not be weighable, or it may come from someone else's conversations)";

/** A weight-log entry as the memory routes show it: source, changes (deltas or values), time, reason. Never text. */
function weightChangeView(entry: { ts: string; source: string; changes: Record<string, unknown>; reason?: string }): Record<string, unknown> {
  // No turn id: it names a turn of a conversation; the log file keeps it.
  return { at: entry.ts, source: entry.source, changes: entry.changes, ...(entry.reason ? { reason: entry.reason } : {}) };
}

/**
 * Who may see or manage a memory of this store (#188). The default store: a shared memory, one of the install's, or a
 * chat-derived memory of the viewer's own conversations (adminMayManageMemory). A User agent's store is its owner's
 * (design §4.4): once the sink let the caller in, every memory in it is theirs.
 *
 * The User-store branch states that rule; it changes no answer today. Every session key that isn't a Console key,
 * `user:` keys included, reads as install-owned (memoryOwnerKeyOfSession), and adminMayManageMemory accepts every
 * install-owned memory, so a User store would give the same answer without the branch. If a session key's owner is
 * ever read from `user:` keys, this branch is what keeps a User store the owner's, and a check for it is due then.
 */
function mayManage(store: AgentDataStore, memory: WeightableMemory, viewerKey: string | undefined): boolean {
  if (store.store === "user") return true;
  return adminMayManageMemory(memory, viewerKey);
}

/** The config, read again under the write lock, or the answer when it doesn't load. */
export type LoadedConfig = { ok: true; config: MindStoneConfig | undefined } | { ok: false; answer: RouteAnswer };

/**
 * "What I learned" (#317 phase 2): memories learned in this store and still in memory, newest first. `limit` (1 to
 * 100, default 20) and `before` (the previous page's last id) as the query has them. `viewerKey`: the default store's
 * viewer (the forwarded user's owner key), who sees the install's memories and their own.
 */
export function learnedListAnswer(store: AgentDataStore, input: { config: MindStoneConfig | undefined; viewerKey: string | undefined; limit: string | null; before: string | null; decisionModel: Record<string, unknown> }): RouteAnswer {
  const before = input.before ?? undefined;
  const limit = input.limit === null ? undefined : Number(input.limit);
  if ((limit !== undefined && (!Number.isInteger(limit) || limit < 1 || limit > LEARNED_LIST_MAX_LIMIT)) || (before !== undefined && !isLearnedMemoryFileId(before))) {
    return { status: 400, body: { ok: false, error: `limit is a whole number from 1 to ${LEARNED_LIST_MAX_LIMIT}; before is a learned memory id` } };
  }
  const viewerKey = input.viewerKey;
  const ownerOf = new Map<string, "you" | "install">();
  const page = listLearnedMemories({
    config: input.config,
    paths: store.paths,
    limit,
    before,
    include: ({ sessionKey, id }) => {
      // A User agent's store is its owner's: every memory in it is theirs.
      if (store.store === "user") {
        ownerOf.set(id, "you");
        return true;
      }
      // The owner rule (#188): a learned memory comes from one person's conversations, so each admin lists only their
      // own. The install's own (the install owner's sessions, or no session recorded) are every admin's; a Console
      // user's own conversations are theirs alone.
      const owner = learnedMemoryOwnerKey(sessionKey);
      if (owner === INSTALL_OWNER_KEY) ownerOf.set(id, "install");
      else if (viewerKey !== undefined && owner === viewerKey) ownerOf.set(id, "you");
      else return false;
      return true;
    },
  });
  // Experiential weighting, read-only (#188): each item's ranker fields (from its front matter) and its latest weight changes.
  const changes = recentWeightChanges(page.items.map((item) => item.memoryId), { limit: WEIGHT_CHANGES_SHOWN, paths: store.paths });
  const lastRecalled = readLastRecalled(page.items.map((item) => item.memoryId), { paths: store.paths });
  const items = page.items.map((item) => ({
    ...item,
    owner: ownerOf.get(item.id) ?? "install",
    weights: { ...item.weights, ...(lastRecalled.has(item.memoryId) ? { lastRecalled: lastRecalled.get(item.memoryId) } : {}) },
    recentWeightChanges: (changes.get(item.memoryId) ?? []).map(weightChangeView),
  }));
  return { status: 200, body: { ok: true, items, ...(page.next ? { next: page.next } : {}), decisionModel: input.decisionModel } };
}

/**
 * One memory's experiential weighting (#188), read-only: the fields SCRI ranking reads and its latest weight changes.
 * `id` is a memory or chunk id. Only a memory the caller may weight; anything else is the same 404 as no such memory.
 */
export function memoryWeightsAnswer(store: AgentDataStore, input: { config: MindStoneConfig | undefined; viewerKey: string | undefined; id: string }): RouteAnswer {
  const id = input.id;
  if (!id || id.length > 1024 || /[\u0000-\u001f]/.test(id)) return { status: 400, body: { ok: false, error: "id is a memory's or chunk's id" } };
  const memory = resolveWeightableMemories([id], { config: input.config, paths: store.paths }).get(id);
  if (!memory || !mayManage(store, memory, input.viewerKey)) {
    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" } };
  }
  const last = readLastRecalled([memory.memoryId], { paths: store.paths }).get(memory.memoryId);
  const fields = { ...readExperientialFields(memory, { paths: store.paths }), ...(last ? { lastRecalled: last } : {}) };
  return {
    status: 200,
    body: {
      ok: true,
      memoryId: memory.memoryId,
      class: memory.class,
      store: memory.store,
      weights: fields,
      recentWeightChanges: (recentWeightChanges([memory.memoryId], { limit: WEIGHT_CHANGES_SHOWN, paths: store.paths }).get(memory.memoryId) ?? []).map(weightChangeView),
    },
  };
}

/** A refusal with its audit event, as the admin routes have always written it. */
// #845: the body's own code, else the audit reason when it is one of the documented codes.
const refused = (status: number, body: Record<string, unknown>, audit: Record<string, unknown>): RouteAnswer => {
  const code = refusalCode(body, audit.reason);
  return { status, body: { ok: false, ...body, ...(code ? { code } : {}) }, audit: { action: "refused", status, ...audit } };
};

/**
 * Undo a learned memory (#317 phase 2): out of memory and out of recall at once, the file kept under learned/.undone/.
 * Only a learned memory's id, which names its file exactly (no path in it), is accepted. Under the write lock, with
 * the config read again; `hold` keeps the store from being removed meanwhile (false: the agent is gone, `unavailable`).
 */
export async function learnedUndoAnswer(store: AgentDataStore, input: {
  segment: string;
  viewerKey: string | undefined;
  withLock: <T>(work: () => T | Promise<T>) => Promise<T>;
  loadConfig: () => LoadedConfig;
  hold: () => boolean;
  unavailable: unknown;
  /** Takes the undone file out of this store's recall index (throws when it can't). */
  unindexMemoryFiles: (config: MindStoneConfig | undefined, files: string[], paths: AgentPaths) => void;
}): Promise<RouteAnswer> {
  let id = "";
  try {
    id = decodeURIComponent(input.segment);
  } catch {
    // Not a valid id: refused below.
  }
  if (!isLearnedMemoryFileId(id)) return refused(400, { error: "not a learned memory id" }, { reason: "invalid", target: "memory_learned", id: input.segment.slice(0, 80) });
  return input.withLock(() => {
    const loaded = input.loadConfig();
    if (!loaded.ok) return loaded.answer;
    if (!input.hold()) return { status: 404, body: input.unavailable };
    // The owner rule (#188): the install's learned memories are every admin's; a Console user's are theirs alone. A
    // User agent's store is its owner's.
    const undoViewer = input.viewerKey;
    const undo = undoLearnedMemory({ config: loaded.config, paths: store.paths, id, include: ({ sessionKey }) => { if (store.store === "user") return true; const owner = learnedMemoryOwnerKey(sessionKey); return owner === INSTALL_OWNER_KEY || owner === undoViewer; } });
    if (!undo.ok) return refused(undo.status, { error: undo.error, code: undo.status === 404 ? "memory_not_found" : "already_undone" }, { reason: undo.status === 404 ? "not_found" : "already_undone", target: "memory_learned", id });
    try {
      input.unindexMemoryFiles(loaded.config, [undo.file], store.paths);
    } catch (error) {
      // Still recallable: the undo is taken back whole, so the list and recall agree.
      restoreLearnedMemory(undo);
      console.warn(`[mindstone] undoing a learned memory failed at the index: ${error instanceof Error ? error.message : String(error)}`);
      return refused(503, { error: "the memory index couldn't be updated; nothing was undone, try again" }, { reason: "index_failed", target: "memory_learned", id });
    }
    return { status: 200, body: { ok: true, id, undone: true }, audit: { action: "memory_learned_undone", id, kind: undo.kind } };
  });
}

/**
 * The owner's weighting settings on one of their memories (#188): critical, evergreen, halfLifeDays (null clears it).
 * The same owner rule and the same 404 as the weights view. A memory file's front matter is rewritten (body untouched);
 * a transcript chunk's or local document's settings go to the weights sidecar. Every change is in the weight log.
 */
export async function memorySettingsAnswer(store: AgentDataStore, input: {
  body: Record<string, unknown>;
  viewerKey: string | undefined;
  withLock: <T>(work: () => T | Promise<T>) => Promise<T>;
  loadConfig: () => LoadedConfig;
  hold: () => boolean;
  unavailable: unknown;
}): Promise<RouteAnswer> {
  const body = input.body;
  const allowed = new Set(["memoryId", "chunkId", "critical", "evergreen", "halfLifeDays"]);
  const id = typeof body.memoryId === "string" ? body.memoryId.trim() : typeof body.chunkId === "string" ? body.chunkId.trim() : "";
  const settingKeys = ["critical", "evergreen", "halfLifeDays"].filter((key) => key in body);
  if (Object.keys(body).some((key) => !allowed.has(key)) || ("memoryId" in body) === ("chunkId" in body) || !id || id.length > 1024 || /[\u0000-\u001f]/.test(id)
    || settingKeys.length === 0
    || ("critical" in body && typeof body.critical !== "boolean") || ("evergreen" in body && typeof body.evergreen !== "boolean") || ("halfLifeDays" in body && !isHalfLifeDays(body.halfLifeDays))) {
    return refused(400, { error: 'send { "memoryId" (or "chunkId"), and any of "critical" (true or false), "evergreen" (true or false), "halfLifeDays" (a whole number from 1 to 3650, or null to clear) }' }, { reason: "invalid", target: "memory_settings" });
  }
  return input.withLock(() => {
    const loaded = input.loadConfig();
    if (!loaded.ok) return loaded.answer;
    if (!input.hold()) return { status: 404, body: input.unavailable };
    const memory = resolveWeightableMemories([id], { config: loaded.config, paths: store.paths }).get(id);
    if (!memory || !mayManage(store, memory, input.viewerKey)) {
      return refused(404, { error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" }, { reason: "not_found", target: "memory_settings" });
    }
    let result: ReturnType<typeof setMemoryWeightSettings>;
    try {
      result = setMemoryWeightSettings({
        memory,
        paths: store.paths,
        ...("critical" in body ? { critical: body.critical as boolean } : {}),
        ...("evergreen" in body ? { evergreen: body.evergreen as boolean } : {}),
        ...("halfLifeDays" in body ? { halfLifeDays: body.halfLifeDays as number | null } : {}),
      });
    } catch (error) {
      if (error instanceof ExperientialStoreError) return refused(409, { error: error.message }, { reason: "store", target: "memory_settings" });
      throw error;
    }
    return { status: 200, body: { ok: true, memoryId: memory.memoryId, weights: result.fields }, audit: { action: "memory_settings_changed", memoryId: memory.memoryId, settings: settingKeys } };
  });
}

// --- The person's own marks (#188): what came up in a conversation, and "This helped" / "This prevented a mistake" ---

/** How a memory came up in a conversation: Ranked Recall put it in a turn's prompt, the agent's search showed it, or its read opened it. */
export type ConversationMemoryHow = "injected" | "searched" | "read";
const HOW_ORDER: readonly ConversationMemoryHow[] = ["injected", "searched", "read"];

/** One memory that came up in a conversation, as the read route lists it. */
export type ConversationMemory = { memoryId: string; title?: string; how: ConversationMemoryHow[]; lastAt: string; canMark: boolean };

/** One answer for every memory the person can't mark in that conversation, so none says another person's memory exists. */
const NO_MARKABLE_MEMORY = "no memory you can mark came up in that conversation with that id (it may not exist, it may not be weighable, it may come from someone else's conversations, or it didn't come up in that conversation)";
const FEEDBACK_SHAPE = 'send { "memoryId" (or "chunkId"), "conversationId" (the conversation it came up in), "outcome" ("helped" or "prevented") }';
const CONVERSATION_UNREADABLE = "the conversation could not be read";

/** A conversation id as a body or path carries it: one line of 1 to 256 characters. */
function isConversationId(value: unknown): value is string {
  return typeof value === "string" && /^[^\u0000-\u001F\u007F]{1,256}$/.test(value);
}

/**
 * The person's weighting key in this store, as the turn derives it (index.ts, weightingCallerKeyOfTurn): in the default
 * store the forwarded admin's own key; in a User agent's store the store owner's key, which every session there reads as.
 * So a mark has exactly the scope of the agent's memory_feedback on that person's own turn (mayWeighMemory).
 */
function markCallerKey(store: AgentDataStore, userId: string | undefined): string {
  return store.store === "user" ? weightingCallerKey(undefined) : weightingCallerKey(userId);
}

/**
 * Every memory that came up in one of the caller's conversations in this store (#188), newest first: each memory Ranked
 * Recall injected (`memory_recall_injected`), each the agent's `mindstone_memory_search` showed and each its
 * `mindstone_memory_read` opened (`memory_tool_found`). The conversation is keyed as its turns are (conversationTurnKey,
 * from the caller), not from the request. Only an id that resolves to a memory the person may mark (mayWeighMemory,
 * the agent path's scope) is listed, so `canMark` is always true: the field stays for the Console's contract.
 * Undefined when the conversation's transcript can't be read.
 */
function conversationMemories(store: AgentDataStore, input: { conversationId: string; config: MindStoneConfig | undefined; classification: LoadedClassificationPolicy; callerKey: string }): ConversationMemory[] | undefined {
  let entries: TranscriptEntry[];
  try {
    entries = readTranscriptEntries(conversationTurnKey(store.sessionKeyFor(input.conversationId), input.classification, store.paths), { paths: store.paths });
  } catch {
    return undefined;
  }
  const raw = new Map<string, { how: Set<ConversationMemoryHow>; lastAt: string; title?: string }>();
  const note = (id: unknown, how: ConversationMemoryHow, at: string, title?: unknown) => {
    if (typeof id !== "string" || !id || id.length > 1024 || /[\u0000-\u001f]/.test(id)) return;
    const seen = raw.get(id) ?? { how: new Set<ConversationMemoryHow>(), lastAt: at };
    seen.how.add(how);
    if (at > seen.lastAt) seen.lastAt = at;
    if (seen.title === undefined && typeof title === "string" && title) seen.title = title;
    raw.set(id, seen);
  };
  for (const entry of entries) {
    if (entry.role !== "event") continue;
    const metadata = entry.metadata ?? {};
    const at = typeof entry.timestamp === "string" ? entry.timestamp : "";
    if (metadata.event === "memory_recall_injected" && Array.isArray(metadata.hits)) {
      for (const hit of metadata.hits as Array<{ id?: unknown; title?: unknown } | null>) note(hit?.id, "injected", at, hit?.title);
    } else if (metadata.event === MEMORY_TOOL_FOUND_EVENT && (metadata.tool === "search" || metadata.tool === "read") && Array.isArray(metadata.ids)) {
      for (const id of metadata.ids) note(id, metadata.tool === "search" ? "searched" : "read", at);
    }
  }
  const resolved = resolveWeightableMemories([...raw.keys()], { config: input.config, paths: store.paths });
  const byMemory = new Map<string, { how: Set<ConversationMemoryHow>; lastAt: string; title?: string; canMark: boolean }>();
  for (const [id, seen] of raw) {
    const memory = resolved.get(id);
    // An id is listed only once it resolves to a memory: one that doesn't (an undone learned memory, a transcript chunk
    // out of the index, a knowledge-base document, LOG.md) can't be told apart from another person's, so neither its
    // id nor its recorded title is listed (recall isn't scoped by person, #71).
    if (memory === undefined) continue;
    // Only a memory the person may mark is listed (the mark's own rule, mayWeighMemory): a shared memory or the
    // caller's own. Another person's and, on the admin route, the install's chat-derived memories aren't listed.
    if (!mayWeighMemory(memory, input.callerKey)) continue;
    const memoryId = memory.memoryId;
    const item = byMemory.get(memoryId) ?? { how: new Set<ConversationMemoryHow>(), lastAt: seen.lastAt, canMark: false };
    for (const how of seen.how) item.how.add(how);
    if (seen.lastAt > item.lastAt) item.lastAt = seen.lastAt;
    if (item.title === undefined && seen.title !== undefined) item.title = seen.title;
    item.canMark = true;
    byMemory.set(memoryId, item);
  }
  return [...byMemory.entries()]
    .map(([memoryId, item]) => ({ memoryId, ...(item.title !== undefined ? { title: item.title } : {}), how: HOW_ORDER.filter((how) => item.how.has(how)), lastAt: item.lastAt, canMark: item.canMark }))
    .sort((a, b) => (a.lastAt === b.lastAt ? a.memoryId.localeCompare(b.memoryId) : a.lastAt < b.lastAt ? 1 : -1));
}

/**
 * The memories that came up in one of the caller's conversations (#188), read-only: `{ memoryId, title?, how, lastAt,
 * canMark }`, newest first. A conversation with nothing recorded (or none of the caller's) lists none.
 */
export function conversationMemoriesAnswer(store: AgentDataStore, input: { conversationId: string; userId: string | undefined; config: MindStoneConfig | undefined; classification: LoadedClassificationPolicy }): RouteAnswer {
  const memories = conversationMemories(store, { conversationId: input.conversationId, config: input.config, classification: input.classification, callerKey: markCallerKey(store, input.userId) });
  if (!memories) return { status: 503, body: { ok: false, error: CONVERSATION_UNREADABLE, code: "service_unavailable" } };
  return { status: 200, body: { ok: true, conversationId: input.conversationId, memories } };
}

/**
 * A person's own "This helped" or "This prevented a mistake" on a memory that came up in one of their conversations
 * (#188): `hits` +1 or `prevented` +1 and `last_applied` now, logged `source: "owner"` with `reason: "owner_helped"`
 * or `"owner_prevented"`, at most once each per memory per conversation per UTC day (the owner's own caps). The memory
 * must be one the person may weight (the agent path's scope) and must have come up in that conversation, else the one
 * 404. Under the write lock, with the config read again; `hold` keeps the store from being removed meanwhile.
 */
export async function memoryFeedbackAnswer(store: AgentDataStore, input: {
  body: Record<string, unknown>;
  userId: string | undefined;
  classification: (config: MindStoneConfig | undefined) => LoadedClassificationPolicy;
  withLock: <T>(work: () => T | Promise<T>) => Promise<T>;
  loadConfig: () => LoadedConfig;
  hold: () => boolean;
  unavailable: unknown;
}): Promise<RouteAnswer> {
  const body = input.body;
  const allowed = new Set(["memoryId", "chunkId", "conversationId", "outcome"]);
  const id = typeof body.memoryId === "string" ? body.memoryId.trim() : typeof body.chunkId === "string" ? body.chunkId.trim() : "";
  const conversationId = body.conversationId;
  const outcome = body.outcome;
  if (Object.keys(body).some((key) => !allowed.has(key)) || ("memoryId" in body) === ("chunkId" in body) || !id || id.length > 1024 || /[\u0000-\u001f]/.test(id)
    || !isConversationId(conversationId) || (outcome !== "helped" && outcome !== "prevented")) {
    return refused(400, { error: FEEDBACK_SHAPE }, { reason: "invalid", target: "memory_feedback" });
  }
  return input.withLock(() => {
    const loaded = input.loadConfig();
    if (!loaded.ok) return loaded.answer;
    if (!input.hold()) return { status: 404, body: input.unavailable };
    const callerKey = markCallerKey(store, input.userId);
    const classification = input.classification(loaded.config);
    const memory = resolveWeightableMemories([id], { paths: store.paths, config: loaded.config }).get(id);
    if (!memory || !mayWeighMemory(memory, callerKey)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }, { reason: "not_found", target: "memory_feedback" });
    // It came up in that conversation, as the read route lists it: so a conversation id can't be made up to pass the cap.
    const cameUp = conversationMemories(store, { conversationId, config: loaded.config, classification, callerKey });
    if (!cameUp) return refused(503, { error: CONVERSATION_UNREADABLE, code: "service_unavailable" }, { reason: "unreadable", target: "memory_feedback" });
    if (!cameUp.some((item) => item.memoryId === memory.memoryId)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }, { reason: "not_found", target: "memory_feedback" });
    const conversationKey = weightingConversationKey(conversationTurnKey(store.sessionKeyFor(conversationId), classification, store.paths));
    let result: ReturnType<typeof recordOwnerFeedback>;
    try {
      result = recordOwnerFeedback({ memory, outcome, conversationKey, ...(id !== memory.memoryId ? { chunkId: id } : {}), paths: store.paths });
    } catch (error) {
      if (error instanceof ExperientialStoreError) return refused(409, { error: error.message }, { reason: "store", target: "memory_feedback" });
      throw error;
    }
    const recorded = result.applied ? "applied" : "capped";
    return { status: 200, body: { ok: true, memoryId: memory.memoryId, outcome, result: recorded, weights: result.fields }, audit: { action: "memory_feedback_recorded", memoryId: memory.memoryId, outcome, result: recorded, conversationId } };
  });
}
