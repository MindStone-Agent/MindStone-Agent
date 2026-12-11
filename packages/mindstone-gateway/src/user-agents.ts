/**
 * Users' agents at turn time (#391, MULTI_USER_AGENTS_DESIGN.md §4.1 rows 1-3, §5.3): who is asking, whether they own
 * the agent they name, the session a User agent's conversation is kept in, and what such a turn may use.
 *
 * - The caller comes from what the gateway already reads: the Console's forwarded user id and role, or no role header
 *   at all (the install's own client: the CLI, a script, REST, RPC, App Engine). Those headers aren't signed yet: any
 *   holder of the service token can name any user (#394). Users' agents stay behind `multiUser.enabled`, which is not
 *   released before that.
 * - Ownership is by owner key (`console:<user part>`), never by role: an Admin who owns a User agent reaches it, and no
 *   one reaches someone else's. The install caller owns none.
 */
import { consoleSessionKeyPart, consoleUserOwnerKey, isUserAgentStore, multiUserEnabled, todoSettings, type AgentPaths, type MindStoneConfig } from "@mindstone-agent/core";

/** Who a request is for. */
export type TurnCaller = {
  /** "install": no role header (the install's own client). "admin" / "user": the role the Console forwarded. */
  role: "install" | "admin" | "user";
  /** The forwarded user id, when there is one. */
  userId?: string;
  /** consoleSessionKeyPart(userId): the user's part of a session key (design §4.2). */
  userKey?: string;
  /** consoleUserOwnerKey(userId): the key a User agent's record names as its owner. */
  ownerKey?: string;
};

/** The install's own client: owns no User agent. */
export const INSTALL_CALLER: TurnCaller = Object.freeze({ role: "install" as const });

/**
 * The caller of a request, from the forwarded user (`x-mindstone-user-id`, `x-mindstone-user-role`): no role header is
 * the install; role "admin" (any case) an Admin; any other role, a blank one included, a User.
 */
export function turnCallerOf(forwarded: { userId?: string; userRole?: string }, roleHeaderSent: boolean): TurnCaller {
  if (!roleHeaderSent && !forwarded.userRole) return INSTALL_CALLER;
  const role = forwarded.userRole?.toLowerCase() === "admin" ? "admin" : "user";
  if (!forwarded.userId) return { role };
  return { role, userId: forwarded.userId, userKey: consoleSessionKeyPart(forwarded.userId), ownerKey: consoleUserOwnerKey(forwarded.userId) };
}

/** Whether an agent id claims to be a User agent: the "ua-" prefix in any case. */
export function claimsUserAgent(agentId: string): boolean {
  return agentId.toLowerCase().startsWith("ua-");
}

/** Whether this caller owns this record: the same owner key, whatever the role. */
export function callerOwns(caller: TurnCaller, record: { ownerKey: string } | undefined): boolean {
  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey;
}

/** The first part of every User agent session key. Kept for them: no caller may name one (reservedSessionKey). */
export const USER_AGENT_SESSION_PREFIX = "user:";

/**
 * A User agent's conversation (#391): `user:<user part>:<agent id>:<conversation part>`. One per user, agent and
 * Console conversation; `no-conversation` when the Console sends none. Never the install's single session.
 */
export function userAgentSessionKey(caller: TurnCaller, agentId: string, conversationId: string | undefined): string {
  if (!caller.userKey) throw new Error("a User agent's session needs the caller's user id");
  return [USER_AGENT_SESSION_PREFIX.slice(0, -1), caller.userKey, agentId, conversationId ? consoleSessionKeyPart(conversationId) : "no-conversation"].join(":");
}

/** Whether a session key a caller names is one kept for User agents (the prefix in any case), with Users' agents on. */
export function reservedSessionKey(config: MindStoneConfig | undefined, sessionKey: unknown): boolean {
  return multiUserEnabled(config) && typeof sessionKey === "string" && sessionKey.trim().toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);
}

/** The refusal for a session key kept for User agents: the same for every surface. */
export const RESERVED_SESSION_KEY_TEXT = "session keys starting with \"user:\" are kept for Users' agents";
export const RESERVED_SESSION_KEY_CODE = "reserved_session_key";

/**
 * The key per-conversation state held in this process is kept under (runs, the classification lock, the working
 * note's ceiling log): the session key for the default store, as today, and the store and the session key for a User
 * agent, so two stores never share it even with the same session key.
 */
export function storeSessionKey(paths: AgentPaths, sessionKey: string): string {
  return isUserAgentStore(paths) ? `${paths.agentId}\u0000${sessionKey}` : sessionKey;
}

/**
 * What a User agent's own turn may use (design §5.3, Q6 A): its own memory (search and read, the save tools,
 * memory_feedback, learning, the working note, its MEMORY.md and its own invariants), the todo tool and kb_search on its
 * own Documents; no web, MCP, delegation, sandbox, built-in tools, skills, personas or persona/skill/network proposals.
 * Undefined for every other turn: nothing about it changes. #395 makes these grants the Admin's policy.
 */
export type TurnCapabilities = {
  memory: true;
  todo: boolean;
  kbSearch: true;
  /** Ranked Recall, from the agent's record. */
  rankedRecall: boolean;
  web: false;
  mcp: false;
  delegate: false;
  sandbox: false;
  builtinTools: false;
  skills: false;
  personas: false;
  proposeComponents: false;
};

export function capabilitiesForTurn(config: MindStoneConfig | undefined, paths: AgentPaths, record: { rankedRecall: boolean } | undefined): TurnCapabilities | undefined {
  if (!isUserAgentStore(paths)) return undefined;
  return {
    memory: true,
    todo: todoSettings(config).enabled,
    kbSearch: true,
    rankedRecall: record?.rankedRecall === true,
    web: false,
    mcp: false,
    delegate: false,
    sandbox: false,
    builtinTools: false,
    skills: false,
    personas: false,
    proposeComponents: false,
  };
}

/** The readable answer for a request that names another model for a User agent (#417): the model is fixed. */
export function lockedModelRefusalText(model: string): string {
  return `This agent uses ${model}, chosen when it was created. To use a different model, create a new agent.`;
}

/** The readable answer when a User agent has no model to run on: never Pi's default. */
export const NO_USER_AGENT_MODEL_TEXT = "This agent has no model to run on. Ask your administrator to set a default model (routing.defaultModel) or a list of available models.";
