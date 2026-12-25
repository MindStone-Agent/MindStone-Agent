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
import { clearTodo, peekWorkingNote, rotateConnectorSession, todoSettings, type AgentPaths, type MindStoneConfig, type UserAgentRecord } from "@mindstone-agent/core";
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

export type RouteAnswer = { status: number; body: unknown };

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
