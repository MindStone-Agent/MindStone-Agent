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
  adminMayManageMemory,
  clearTodo,
  isHalfLifeDays,
  isLearnedMemoryFileId,
  learnedMemoryOwnerKey,
  listLearnedMemories,
  peekWorkingNote,
  readExperientialFields,
  readLastRecalled,
  recentWeightChanges,
  resolveWeightableMemories,
  restoreLearnedMemory,
  rotateConnectorSession,
  setMemoryWeightSettings,
  todoSettings,
  undoLearnedMemory,
  type AgentPaths,
  type MindStoneConfig,
  type UserAgentRecord,
  type WeightableMemory,
} from "@mindstone-agent/core";
import { todoForConsole } from "./todo-tool.js";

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

const NO_PLAN = { ok: false, error: "no plan for that conversation" } as const;

/**
 * A conversation's plan (#342 item 3): GET shows it, DELETE clears it. `hold` keeps the store from being removed while
 * the plan is cleared (false: the store is gone, and the answer is `unavailable`).
 */
export function planAnswer(store: AgentDataStore, input: { method: string | undefined; conversationId: string; config: MindStoneConfig | undefined; hold: () => boolean; unavailable: unknown }): RouteAnswer {
  const sessionKey = store.sessionKeyFor(input.conversationId);
  if (input.method === "GET") {
    // Off (tools.todo.enabled false), no plan is shown, as none is placed in a prompt.
    if (!todoSettings(input.config).enabled) return { status: 404, body: NO_PLAN };
    const plan = todoForConsole(input.config, sessionKey, store.paths);
    if (!plan.exists || plan.corrupt || plan.items.length === 0) return { status: 404, body: NO_PLAN };
    return { status: 200, body: { ok: true, items: plan.items, counts: plan.counts, ...(plan.updatedAt ? { updatedAt: plan.updatedAt } : {}) } };
  }
  if (input.method === "DELETE") {
    if (!input.hold()) return { status: 404, body: input.unavailable };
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
 * The working note of one conversation (#317 phase 2, PR 2; #201): its items with their citations, and how many owner
 * messages wait for the next update. Read only: a corrupt file is reported, never moved. `sessionKey` is the admin
 * route's own query on the default store, or `store.sessionKeyFor(conversation)` on the owner mount.
 */
export function workingNoteAnswer(store: AgentDataStore, sessionKey: string, settings: WorkingNoteSettings): RouteAnswer {
  let peek: ReturnType<typeof peekWorkingNote>;
  try {
    peek = peekWorkingNote(sessionKey, store.paths);
  } catch {
    return { status: 503, body: { ok: false, error: "the working note could not be read" } };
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
    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY } };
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
const refused = (status: number, body: Record<string, unknown>, audit: Record<string, unknown>): RouteAnswer => ({ status, body: { ok: false, ...body }, audit: { action: "refused", status, ...audit } });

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
    if (!undo.ok) return refused(undo.status, { error: undo.error }, { reason: undo.status === 404 ? "not_found" : "already_undone", target: "memory_learned", id });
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
      return refused(404, { error: NO_WEIGHABLE_MEMORY }, { reason: "not_found", target: "memory_settings" });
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
