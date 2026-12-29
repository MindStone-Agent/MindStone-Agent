/**
 * Users' agents at turn time (#391, MULTI_USER_AGENTS_DESIGN.md §4.1 rows 1-3, §5.3): who is asking, whether they own
 * the agent they name, the session a User agent's conversation is kept in, and what such a turn may use.
 *
 * - The caller comes from the identity the gateway's check recorded (#394, identity-signature.ts): the user id and role
 *   the Console signed, or no identity at all (the install's own client: the CLI, a script, REST, RPC, App Engine).
 *   With `multiUser.enabled` on, signed identity is enforced, so a request that names a user without a valid signature
 *   is refused before a User agent is looked up.
 * - Ownership is by owner key (`console:<user part>`), never by role: an Admin who owns a User agent reaches it, and no
 *   one reaches someone else's. The install caller owns none.
 */
import { agentStoreKey, consoleSessionKeyPart, consoleUserOwnerKey, isUserAgentStore, multiUserEnabled, type AgentPaths, type MindStoneConfig, type MindStoneTurnComponents } from "@mindstone-agent/core";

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
 * Console conversation; `%no-conversation` when the Console sends none, which no conversation id can encode to
 * (consoleSessionKeyPart never writes "%n"). Never the install's single session.
 */
export const NO_CONVERSATION_PART = "%no-conversation";
export function userAgentSessionKey(caller: TurnCaller, agentId: string, conversationId: string | undefined): string {
  if (!caller.userKey) throw new Error("a User agent's session needs the caller's user id");
  return [USER_AGENT_SESSION_PREFIX.slice(0, -1), caller.userKey, agentId, conversationId ? consoleSessionKeyPart(conversationId) : NO_CONVERSATION_PART].join(":");
}

/**
 * Whether a session key a caller names is one kept for User agents, with Users' agents on: the prefix in any case,
 * full-width or other compatibility forms (NFKC), and with spaces, control and invisible format characters taken out.
 */
export function reservedSessionKey(config: MindStoneConfig | undefined, sessionKey: unknown): boolean {
  if (!multiUserEnabled(config) || typeof sessionKey !== "string") return false;
  return sessionKey.normalize("NFKC").replace(/[\s\p{Cc}\p{Cf}]/gu, "").toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);
}

/** The refusal for a session key kept for User agents: the same for every surface. */
export const RESERVED_SESSION_KEY_TEXT = "session keys starting with \"user:\" are kept for Users' agents";
export const RESERVED_SESSION_KEY_CODE = "reserved_session_key";

/**
 * The key per-conversation state held in this process is kept under (the classification lock, the working note's
 * ceiling log): the store and the session key, so two stores never share it, even when a caller names a session key
 * that spells out another store's key.
 */
export function storeSessionKey(paths: AgentPaths, sessionKey: string): string {
  return `${agentStoreKey(paths)}\u0000${sessionKey}`;
}

/**
 * What a User agent's own turn opens or keeps closed through this object (design §5.3, Q6 A), each field read where it
 * gates: Ranked Recall from the agent's record, and the web tools and delegation, which the install's settings could
 * otherwise offer a User agent (tools.web.audiences, routing.delegation.nonOwner). Everything else a User agent's turn
 * lacks (MCP tools, the sandbox, built-in tools, skills, a persona, persona, skill and network proposals) is closed by
 * its audience, `agent_owner`, which every owner check refuses; what it has (its own memory, todo, kb_search on its own
 * Documents) is opened by name at each tool's own gate. Undefined for every other turn: nothing about it changes. #395
 * adds a field here for each grant it makes the Admin's, and reads it at that gate.
 */
export type TurnCapabilities = {
  /** Ranked Recall, from the agent's record. */
  readonly rankedRecall: boolean;
  /** The web tools: off (a policy grant with #395). */
  readonly web: false;
  /** Delegation: off (later work, design §5.3). */
  readonly delegate: false;
  /**
   * Its knowledge base grants (#530), read only by knowledgebasesForTurn: its own Documents, no install knowledge base
   * (#395 sets `available` from the policy) and no persona's private knowledge base. The persona knowledge base grant's
   * entries are defined (#766, `PersonaKnowledgebaseGrant`); this stays the empty list, typed so, until #395's policy
   * fills it and #398 sets the answering persona.
   */
  readonly knowledgebases: { readonly documents: true; readonly available: readonly []; readonly personaKnowledgebases: readonly [] };
};

export function capabilitiesForTurn(_config: MindStoneConfig | undefined, paths: AgentPaths, record: { rankedRecall: boolean } | undefined): TurnCapabilities | undefined {
  if (!isUserAgentStore(paths)) return undefined;
  return { rankedRecall: record?.rankedRecall === true, web: false, delegate: false, knowledgebases: { documents: true, available: [], personaKnowledgebases: [] } };
}

/**
 * A User agent's turn components (#391): no skills and no knowledge base lists at all. An absent list means "every
 * one", so a turn without a persona would otherwise allow every installed skill and global KB to whatever reads them.
 * Fresh lists on every call, so nothing one turn adds to its lists reaches another turn.
 */
export function userAgentTurnComponents(): MindStoneTurnComponents & { skills: string[]; globalKnowledgebases: string[]; stepKnowledgebases: string[] } {
  return { skills: [], globalKnowledgebases: [], stepKnowledgebases: [] };
}

/** The readable answer for a request that names another model for a User agent (#417): the model is fixed. */
export function lockedModelRefusalText(model: string): string {
  return `This agent uses ${model}, chosen when it was created. To use a different model, create a new agent.`;
}

/** The readable answer when a User agent's model is one the install doesn't have (any more): never another model. */
export function unavailableUserAgentModelText(model: string): string {
  return `This agent's model, ${model}, isn't available on this install. Ask your administrator.`;
}

/** The readable answer when a User agent has no model to run on: never Pi's default. */
export const NO_USER_AGENT_MODEL_TEXT = "This agent has no model to run on. Ask your administrator to set a default model (routing.defaultModel) or a list of available models.";
