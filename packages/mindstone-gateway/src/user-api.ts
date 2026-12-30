/**
 * A User's own agents (#391, second slice, part b; MULTI_USER_AGENTS_DESIGN.md §4.1 to §4.4): `/user/agents` to list, create,
 * rename, describe, switch Ranked Recall for and remove them, the options the creation form needs, and the owner's
 * approvals queue for an agent's memory proposals.
 *
 * - Behind `multiUser.enabled` (host-only): off, every `/user/*` path is the gateway's plain "not found" (code
 *   `user_api_disabled`, #845).
 * - The Console server calls these with the admin credential and forwards who is asking (`x-mindstone-user-id`,
 *   `x-mindstone-user-role`); any role passes, an Admin included (an Admin may own User agents too). The owner is
 *   always the forwarded user's owner key, never anything in the body. Who is asking is read from the identity check's
 *   record (#394, identity-signature.ts), never the raw headers: with `multiUser.enabled` on, signed identity is always
 *   enforced, so these routes take a `request` signature, headers sent unsigned are refused (401
 *   `identity_signature_required`) before any route here runs, and a request with no identity headers is the install
 *   caller, which owns nothing (400 `user_required`).
 * - Every route that names an agent resolves it through the turn's owner check (turnAgentStore): an agent of someone
 *   else, an unknown id, a removed one and a malformed one all get the same 404 bytes as a turn does, and nothing is
 *   stored.
 * - The model is chosen at creation from the models Users may use, then fixed: a change is refused readably.
 */
import { createHash } from "node:crypto";
import { join } from "node:path";
import type { IncomingMessage, ServerResponse } from "node:http";
import {
  ApprovalActionError,
  ApprovalStore,
  UserAgentStoreError,
  agentDescriptionProblem,
  agentFolder,
  appendTranscriptEntry,
  approveProposedAction,
  checkApprovable,
  createUserAgent,
  isAutoRecallEnabled,
  maxAgentsPerUser,
  multiUserEnabled,
  readUserAgentIndex,
  rejectProposedAction,
  removeUserAgentFolder,
  resolveConfigPath,
  runtimePathsFromEnv,
  tryPathsForAgent,
  updateUserAgentIndex,
  writeUserAgentIdentity,
  isRecordModelId,
  modelAllowlist,
  userAgentNameKey,
  type AgentPaths,
  type LoadedClassificationPolicy,
  type MindStoneConfig,
  type ModelAllowlist,
  type ProposedAction,
  type UserAgentRecord,
} from "@mindstone-agent/core";
import { decideAdminAccess } from "./admin-api.js";
import { classificationResetAnswer, conversationIdOf, conversationMemoriesAnswer, learnedListAnswer, learnedUndoAnswer, memoryFeedbackAnswer, memorySettingsAnswer, memoryWeightsAnswer, planAnswer, workingNoteAnswer, type AgentDataStore, type LoadedConfig, type RouteAnswer, type WorkingNoteSettings, workingNoteClearAnswer, workingNoteReplaceAnswer } from "./agent-data-routes.js";
import { forwardedIdentityOf, identityRefusal } from "./identity-signature.js";
import { callerOwns, claimsUserAgent, type TurnCaller } from "./user-agents.js";
import { issueTeamsLinkCode, refreshTeamsLinkRole, removeTeamsLinksOfUser, setTeamsLinkAgent, teamsConversationPart, teamsDefaultAgentId, teamsLinkOfUser, TeamsLinksError, type TeamsLinkRole } from "./teams-links.js";

/** What the routes take from the gateway (index.ts), so this module never imports it. */
export type UserApiDeps = {
  sendJson: (res: ServerResponse, status: number, body: unknown) => void;
  readBody: (req: IncomingMessage, res: ServerResponse) => Promise<Record<string, unknown> | undefined>;
  /** The gateway's one config reader (readGatewayConfigFile): the file as it loads now, or the last config that loaded. */
  readConfig: (configPath: string) => { config?: MindStoneConfig };
  /** Who is asking, exactly as a turn resolves it (the forwarded user, read as the turn reads it, then turnCallerOf). */
  callerOf: (req: IncomingMessage) => TurnCaller;
  /** The forwarded role as the identity check recorded it (#394): signed where it is enforced, never the raw header. */
  userRoleOf: (req: IncomingMessage) => string | undefined;
  audit: (dataDir: string, event: Record<string, unknown>) => void;
  /** The turn's owner check (turnAgentStore, #391 part a). */
  agentStore: (agentId: string, config: MindStoneConfig | undefined, caller: TurnCaller) => { ok: true; paths: AgentPaths; record?: UserAgentRecord } | { ok: false; error: unknown };
  /** The turn's refusal for an agent this request can't use: the same bytes here. */
  agentUnavailableBody: unknown;
  /** Whether the install can run this model (a model Pi knows, on the Pi routes). */
  modelAvailable: (config: MindStoneConfig | undefined, model: string) => Promise<boolean>;
  /** What Pi says about each model it lists (provider, context window), for the form; empty off the Pi routes. */
  modelDetails: (config: MindStoneConfig | undefined) => Promise<ReadonlyMap<string, { provider: string; contextWindowTokens?: number }>>;
  /** Whether a run is going on in this agent store. */
  storeBusy: (storeKey: string) => boolean;
  /** Waits for the background work running in this agent store to finish (store-work.ts); false when some still runs after `timeoutMs`. */
  drainStore: (storeKey: string, timeoutMs: number) => Promise<boolean>;
  /** The admin write lock (approvals are decided under it, as on the admin route). */
  withWriteLock: <T>(work: () => T | Promise<T>) => Promise<T>;
  indexMemoryNow: (config: MindStoneConfig | undefined, paths: AgentPaths) => void;
  /** Whether data classification is on (a conversation's level can be reset, #531). */
  classificationOn: (config: MindStoneConfig | undefined) => boolean;
  /** Whether the Teams channel holds replies for approval: linked people are then answered by the shared agent (#491). */
  teamsRepliesReviewed: (config: MindStoneConfig | undefined) => boolean;
  /** The one sink for an agent's data outside the turn (agentDataStore, #531): the turn's owner check, then the store. */
  agentDataStore: (input: { surface: "owner"; agentId: string; config: MindStoneConfig | undefined; caller: TurnCaller }) => { ok: true; store: AgentDataStore } | { ok: false };
  /** Whether the identity check verified a request signature on this request (#394): never the raw headers. */
  signedRequest: (req: IncomingMessage) => boolean;
  /** Holds a store for the rest of the request (holdStoreFor), so a removal waits; false when the agent is gone. */
  holdStore: (req: IncomingMessage, paths: AgentPaths) => boolean;
  /** The loaded classification policy for a config, as the turn resolves it (classificationPolicyFor): one per loaded config. */
  classification: (config: MindStoneConfig | undefined) => LoadedClassificationPolicy;
  /** The install's working-note settings, as the admin route shows them. */
  workingNoteSettings: (config: MindStoneConfig | undefined) => WorkingNoteSettings;
  /** The config read again under the write lock (the memory writes), as the admin routes read it. */
  loadConfigUnderLock: (configPath: string) => LoadedConfig;
  /** Takes undone learned files out of a store's recall index (throws when it can't), as the admin undo does. */
  unindexMemoryFiles: (config: MindStoneConfig | undefined, files: string[], paths: AgentPaths) => void;
  /** The decision model's status, as the admin learned list shows it. */
  decisionModelStatus: (config: MindStoneConfig | undefined) => Record<string, unknown>;
};

/** The Teams conversation whose classification level a person can reset, for the link state (#531 on #491). */
function teamsLevelResetOf(
  link: { agentId?: string; lastConversationId?: string } | undefined,
  owned: ReadonlyArray<{ id: string; createdAt: string }>,
  role: TeamsLinkRole,
  classificationOn: boolean,
): { agentId: string } | null {
  if (!link?.lastConversationId || !classificationOn) return null;
  const agentId = link.agentId ?? teamsDefaultAgentId(role, owned);
  return agentId && owned.some((agent) => agent.id === agentId) ? { agentId } : null;
}

export const TEAMS_CODE_RATE_LIMITED_TEXT = "You asked for too many Teams link codes. Wait 10 minutes, then ask again.";
export const TEAMS_NOT_LINKED_TEXT = "Your account isn't linked to a Teams account yet. Get a code and send it to the bot in a Teams 1:1 chat first.";
export const TEAMS_LINKS_FAILED_TEXT = "Teams links can't be read on the gateway host right now. Ask your administrator to check it.";
export const TEAMS_NO_CONVERSATION_TEXT = "This agent has no Teams conversation of yours to reset.";

/**
 * The routes for an agent's own data (#531), each `/user/agents/<ua-id>/…` and each a body in agent-data-routes.ts that
 * the admin mount shares. One row per route: what follows the agent id, and its body.
 */
type AgentDataRoute = (
  store: AgentDataStore,
  params: string[],
  context: { req: IncomingMessage; res: ServerResponse; url: URL; config: MindStoneConfig | undefined; configPath: string; deps: UserApiDeps; caller: TurnCaller; dataDir: string; audit: (event: Record<string, unknown>) => void; refused: (status: number, body: { error: string; code: string }) => RouteAnswer },
) => RouteAnswer | Promise<RouteAnswer>;
const AGENT_DATA_ROUTES: ReadonlyArray<{ name: string; path: RegExp; run: AgentDataRoute }> = [
  // A conversation's plan: GET shows it, DELETE clears it (holding the store). The key is the turn's, from the caller.
  { name: "plan", path: /^\/conversations\/([^/]+)\/plan$/, run: (store, [segment], { req, config, deps }) => {
    const conversationId = conversationIdOf(segment!);
    if (conversationId === undefined) return { status: 400, body: { ok: false, error: "a plan needs a conversation id (one line, at most 256 characters)", code: "conversation_invalid" } };
    return planAnswer(store, { method: req.method, conversationId, config, classification: deps.classification(config), hold: () => deps.holdStore(req, store.paths), unavailable: deps.agentUnavailableBody });
  } },
  // A conversation's working note: GET shows it, DELETE clears it and PUT replaces its items (#782), each write holding
  // the store. The key is the turn's, from the caller; never a session key from the request.
  { name: "working-note", path: /^\/conversations\/([^/]+)\/working-note$/, run: async (store, [segment], { req, res, config, deps }) => {
    if (req.method !== "GET" && req.method !== "PUT" && req.method !== "DELETE") return { status: 405, body: { ok: false, error: "This route takes GET, PUT or DELETE.", code: "method_not_allowed" } };
    const conversationId = conversationIdOf(segment!);
    if (conversationId === undefined) return { status: 400, body: { ok: false, error: "a working note needs a conversation id (one line, at most 256 characters)", code: "conversation_invalid" } };
    // Each body takes the note's key from conversationTurnKey (the turn's key), given the classification policy.
    if (req.method === "DELETE") return workingNoteClearAnswer(store, { conversationId, classification: deps.classification(config), hold: () => deps.holdStore(req, store.paths), unavailable: deps.agentUnavailableBody });
    if (req.method === "PUT") {
      const body = await deps.readBody(req, res);
      if (!body) return { status: 0, body: undefined, sent: true };
      return workingNoteReplaceAnswer(store, { conversationId, body, classification: deps.classification(config), hold: () => deps.holdStore(req, store.paths), unavailable: deps.agentUnavailableBody });
    }
    return workingNoteAnswer(store, store.sessionKeyFor(conversationId), deps.workingNoteSettings(config), deps.classification(config));
  } },
  // Reset the classification level of the caller's Teams 1:1 conversation on this agent (#531 on #491): POST. Off with
  // classification off, as the Admin's route is: the gateway's plain "not found" (after the sink, as every data route).
  // The conversation is the caller's own, from their Teams link; never one named in the request.
  { name: "classification-reset", path: /^\/classification\/reset$/, run: async (store, _params, { req, config, deps, caller, dataDir, audit, refused }) => {
    if (!deps.classificationOn(config)) return { status: 404, body: NOT_FOUND };
    if (req.method !== "POST") return refused(405, { error: "This route takes POST.", code: "method_not_allowed" });
    let conversation: string | undefined;
    try {
      conversation = teamsLinkOfUser(dataDir, caller.userId!)?.lastConversationId;
    } catch (error) {
      if (error instanceof TeamsLinksError) return refused(503, { error: TEAMS_LINKS_FAILED_TEXT, code: "teams_links_unavailable" });
      throw error;
    }
    if (!conversation) return refused(404, { error: TEAMS_NO_CONVERSATION_TEXT, code: "no_conversation" });
    const answer = await classificationResetAnswer(store, { conversationId: teamsConversationPart(conversation), hold: () => deps.holdStore(req, store.paths), unavailable: deps.agentUnavailableBody, withLock: deps.withWriteLock });
    if (answer.status === 200) audit({ action: "user_classification_session_reset", agentId: store.agentId, generation: (answer.body as { generation: number }).generation });
    return answer;
  } },
  // What was learned in this agent's store, newest first (?limit=, ?before=): every memory in it is the owner's.
  { name: "memory-learned", path: /^\/memory\/learned$/, run: (store, _params, { req, url, config, deps }) => {
    if (req.method !== "GET") return { status: 405, body: { ok: false, error: "This route takes GET.", code: "method_not_allowed" } };
    return learnedListAnswer(store, { config, viewerKey: undefined, limit: url.searchParams.get("limit"), before: url.searchParams.get("before"), decisionModel: deps.decisionModelStatus(config) });
  } },
  // Undo one learned memory of this agent's store: under the write lock, holding the store.
  { name: "memory-learned-undo", path: /^\/memory\/learned\/([^/]+)\/undo$/, run: (store, [segment], { req, configPath, deps }) => {
    if (req.method !== "POST") return { status: 405, body: { ok: false, error: "This route takes POST.", code: "method_not_allowed" } };
    return learnedUndoAnswer(store, { segment: segment!, viewerKey: undefined, withLock: deps.withWriteLock, loadConfig: () => deps.loadConfigUnderLock(configPath), hold: () => deps.holdStore(req, store.paths), unavailable: deps.agentUnavailableBody, unindexMemoryFiles: deps.unindexMemoryFiles });
  } },
  // One memory's weights in this agent's store (?id=): the install's local documents are never this store's.
  { name: "memory-weights", path: /^\/memory\/weights$/, run: (store, _params, { req, url, config }) => {
    if (req.method !== "GET") return { status: 405, body: { ok: false, error: "This route takes GET.", code: "method_not_allowed" } };
    return memoryWeightsAnswer(store, { config, viewerKey: undefined, id: url.searchParams.get("id") ?? "" });
  } },
  // A memory's weighting settings in this agent's store: under the write lock, holding the store.
  { name: "memory-settings", path: /^\/memory\/settings$/, run: async (store, _params, { req, res, configPath, deps }) => {
    if (req.method !== "POST") return { status: 405, body: { ok: false, error: "This route takes POST.", code: "method_not_allowed" } };
    const body = await deps.readBody(req, res);
    if (!body) return { status: 0, body: undefined, sent: true };
    return memorySettingsAnswer(store, { body, viewerKey: undefined, withLock: deps.withWriteLock, loadConfig: () => deps.loadConfigUnderLock(configPath), hold: () => deps.holdStore(req, store.paths), unavailable: deps.agentUnavailableBody });
  } },
  // The memories that came up in one of the owner's conversations on this agent (#188), each with whether they may mark it.
  { name: "conversation-memories", path: /^\/conversations\/([^/]+)\/memories$/, run: (store, [segment], { req, config, deps }) => {
    if (req.method !== "GET") return { status: 405, body: { ok: false, error: "This route takes GET.", code: "method_not_allowed" } };
    const conversationId = conversationIdOf(segment!);
    if (conversationId === undefined) return { status: 400, body: { ok: false, error: "a conversation's memories need a conversation id (one line, at most 256 characters)", code: "conversation_invalid" } };
    return conversationMemoriesAnswer(store, { conversationId, userId: undefined, config, classification: deps.classification(config) });
  } },
  // The owner's own "This helped" or "This prevented a mistake" on a memory of this agent (#188): under the write lock,
  // holding the store.
  { name: "memory-feedback", path: /^\/memory\/feedback$/, run: async (store, _params, { req, res, configPath, deps }) => {
    if (req.method !== "POST") return { status: 405, body: { ok: false, error: "This route takes POST.", code: "method_not_allowed" } };
    const body = await deps.readBody(req, res);
    if (!body) return { status: 0, body: undefined, sent: true };
    return memoryFeedbackAnswer(store, { body, userId: undefined, classification: deps.classification, withLock: deps.withWriteLock, loadConfig: () => deps.loadConfigUnderLock(configPath), hold: () => deps.holdStore(req, store.paths), unavailable: deps.agentUnavailableBody });
  } },
];

/** The agent-data route a path names: its agent id segment, the row and its parameters. */
function agentDataRouteOf(route: string): { agentId: string; name: string; run: AgentDataRoute; params: string[] } | undefined {
  const head = /^\/user\/agents\/([^/]+)(\/.+)$/.exec(route);
  if (!head) return undefined;
  for (const row of AGENT_DATA_ROUTES) {
    const match = row.path.exec(head[2]!);
    if (match) return { agentId: head[1]!, name: row.name, run: row.run, params: match.slice(1) };
  }
  return undefined;
}

// --- Models Users may choose (the install's list, or routing.defaultModel alone when there is none) ---

/**
 * The install's list of models agents may use (`routing.availableModels`, #546): core's `modelAllowlist`, the same
 * reading every other place that checks a model against the list uses.
 */
export type InstallModelAllowlist = ModelAllowlist;
export function installModelAllowlist(config: MindStoneConfig | undefined): InstallModelAllowlist {
  return modelAllowlist(config);
}

export const NO_MODELS_TEXT = "There is no model to choose for a new agent. Ask your administrator to set a default model (routing.defaultModel) or a list of available models.";
export const MODEL_LIST_INVALID_TEXT = "The install's list of available models can't be read, so no model can be chosen for a new agent. Ask your administrator to fix it.";

/**
 * The models a User may choose for a new agent: the install's list (its members the install can run), or with no
 * list, routing.defaultModel alone. Never every model: a list that can't be read gives none, and so does neither being
 * set, with a readable reason. A User agent never falls back to Pi's own default.
 */
export async function userModelChoices(
  config: MindStoneConfig | undefined,
  allowlist: InstallModelAllowlist,
  available: (model: string) => Promise<boolean>,
): Promise<{ ok: true; models: string[] } | { ok: false; code: "no_models" | "model_list_invalid"; error: string }> {
  if (allowlist.kind === "invalid") return { ok: false, code: "model_list_invalid", error: MODEL_LIST_INVALID_TEXT };
  const fallback = config?.routing?.defaultModel;
  // Never an agent alias (mindstone/<agent>), from the list or as the default: it names an agent, not a model, and a
  // turn reads it as "this agent's model" (core's resolveAgentModelId), which a User agent's fixed model can't be. Every
  // id starting "mindstone/" is left out, not only the aliases of the agents configured now: an id that names no agent
  // today can name one later (an Admin agent made with that id), and the User agent's turns would then run as it.
  const candidates = (allowlist.kind === "list" ? [...allowlist.ids] : fallback ? [fallback] : []).filter((model) => !namesAnAgent(model));
  const models: string[] = [];
  // Only a model an agent's record can keep (provider/model), and that the install can run.
  for (const model of candidates) if (isRecordModelId(model) && (await available(model))) models.push(model);
  return models.length ? { ok: true, models } : { ok: false, code: "no_models", error: NO_MODELS_TEXT };
}

/** An id starting "mindstone/": it names an agent, now or once one is made with that id, so never a User agent's model. */
export function namesAnAgent(model: string): boolean {
  return model.startsWith("mindstone/");
}

export const AGENT_ID_NOT_MODEL_TEXT = "An id starting mindstone/ names an agent, not a model. Choose one of the models listed.";

// --- Fields ---

export const USER_AGENT_NAME_MAX_CHARS = 60;
export const USER_AGENT_NAME_RULE = `1 to ${USER_AGENT_NAME_MAX_CHARS} characters of plain text on one line`;
/** What a name may not hold: line breaks and other control characters, format (zero-width, bidi) and invisible characters. */
const NAME_REFUSED = /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}͏ᅟᅠㅤﾠ⠀]|\p{M}{5,}/u;

/** Why a name can't be used, in words a User can act on, or undefined when it can. */
export function userAgentNameProblem(value: unknown): string | undefined {
  if (typeof value !== "string") return `The name must be text: ${USER_AGENT_NAME_RULE}.`;
  if (NAME_REFUSED.test(value)) return `The name has a line break or a character that isn't plain text: ${USER_AGENT_NAME_RULE}.`;
  const length = [...value.trim()].length;
  if (length === 0) return `The name is empty: ${USER_AGENT_NAME_RULE}.`;
  if (length > USER_AGENT_NAME_MAX_CHARS) return `The name is ${length} characters: ${USER_AGENT_NAME_RULE}.`;
  return undefined;
}

/** A record's etag: it changes with every field a User sees or sets. */
export function userAgentEtag(record: UserAgentRecord): string {
  const fields = [record.id, record.ownerKey, record.name, record.description, record.model, record.rankedRecall, record.createdAt, record.updatedAt ?? ""];
  return `"${createHash("sha256").update(JSON.stringify(fields)).digest("hex").slice(0, 32)}"`;
}

/** One agent as its owner sees it (the agent view, in User scope). */
export type UserAgentView = {
  id: string;
  kind: "owned";
  owner: "you";
  name: string;
  purpose: string;
  /** `follows: "install-default"`: an agent from a version 1 index, which runs on routing.defaultModel. */
  model: { id: string | null; provider: string | null; follows: "own" | "install-default"; contextWindowTokens?: number };
  rankedRecall: boolean;
  createdAt: string;
  updatedAt: string;
  etag: string;
  persona: null;
};

function viewOf(record: UserAgentRecord, details: ReadonlyMap<string, { provider: string; contextWindowTokens?: number }>): UserAgentView {
  const detail = record.model ? details.get(record.model) : undefined;
  return {
    id: record.id,
    kind: "owned",
    owner: "you",
    name: record.name,
    purpose: record.description,
    model: {
      id: record.model,
      provider: record.model ? detail?.provider ?? record.model.split("/")[0]! : null,
      follows: record.model ? "own" : "install-default",
      ...(detail?.contextWindowTokens ? { contextWindowTokens: detail.contextWindowTokens } : {}),
    },
    rankedRecall: record.rankedRecall,
    createdAt: record.createdAt,
    updatedAt: record.updatedAt ?? record.createdAt,
    etag: userAgentEtag(record),
    persona: null,
  };
}

export const MODEL_FIXED_TEXT = "This agent's model was chosen when it was created and stays fixed, so the agent keeps a consistent memory window and behaviour. To use a different model, create a new agent.";
const ADMIN_ONLY_TEXT = "Only an administrator can change an agent's model.";
const RECORD_INVALID_TEXT = "This agent can't be saved: its model isn't written as provider/model. Ask your administrator to check the install's default model.";
const NOT_FOUND = { ok: false, error: "not found", code: "endpoint_not_found" } as const;
/** Users' agents off (#845): the gateway's plain "not found" text, with the code that says why. */
const USER_API_DISABLED = { ok: false, error: "not found", code: "user_api_disabled" } as const;
const APPROVAL_UNAVAILABLE = { ok: false, error: "there is no proposed action with that id for this agent", code: "approval_unavailable" } as const;

function limitText(count: number): string {
  return `You have ${count} agent${count === 1 ? "" : "s"}, the most allowed. Remove one to create another.`;
}

function modelNotAllowedText(models: readonly string[]): string {
  return `That model isn't one you can choose for a new agent. Choose one of: ${models.join(", ")}.`;
}

function header(req: IncomingMessage, name: string): string | undefined {
  const value = req.headers[name];
  const text = Array.isArray(value) ? value[0] : value;
  return text && text.trim() ? text.trim() : undefined;
}

/** The strong etag a PATCH or DELETE was sent with; undefined when it is missing, "*", or weak. */
function strongIfMatch(req: IncomingMessage): string | undefined {
  const value = header(req, "if-match");
  if (!value || value === "*" || /(^|,)\s*W\//i.test(value)) return undefined;
  return value;
}

/** The agent ids the config uses, which a new id never takes (in any case). */
function configAgentIds(config: MindStoneConfig | undefined): string[] {
  const ids = Object.keys(config?.agents ?? {});
  const defaultId = config?.routing?.defaultAgentId;
  return typeof defaultId === "string" ? [...ids, defaultId] : ids;
}

/** The owner's agents a turn can use (the /v1/models rule), newest first. */
function ownedAgents(config: MindStoneConfig | undefined, caller: TurnCaller, dataDir: string): UserAgentRecord[] {
  return readUserAgentIndex(dataDir).agents
    .filter((agent) => callerOwns(caller, agent) && tryPathsForAgent(agent.id, { config }).ok)
    .sort((a, b) => b.createdAt.localeCompare(a.createdAt));
}

/** The /user/* routes. Answers every request it is given (the gateway sends it every path under /user). */
export async function handleUserRequest(req: IncomingMessage, res: ServerResponse, url: URL, deps: UserApiDeps): Promise<void> {
  const paths = runtimePathsFromEnv();
  const configPath = resolveConfigPath(process.env, paths);
  const config = deps.readConfig(configPath).config;
  // Off (or no config has ever loaded): the routes don't exist, the gateway's own "not found" text with code
  // user_api_disabled (#845). One is kept (#491): a person's unlink, so the Console can end a Teams link made while
  // Users' agents were on (deleting the account), and the link never routes again when they're turned back on.
  const unlinkWhileOff = url.pathname === "/user/teams/link" && req.method === "DELETE";
  if (!multiUserEnabled(config) && !unlinkWhileOff) return deps.sendJson(res, 404, USER_API_DISABLED);
  // The role as the identity check recorded it (#394), as the gateway's other any-role routes (usage, a plan) read it.
  const gate = decideAdminAccess({ config, configPath, headers: req.headers, userRole: deps.userRoleOf(req), anyRole: true });
  if (!gate.allowed) return deps.sendJson(res, gate.status, { ok: false, error: gate.error, code: gate.code });
  const route = url.pathname;
  const dataRoute = agentDataRouteOf(route);
  const caller = deps.callerOf(req);
  if (!caller.ownerKey) return deps.sendJson(res, 400, { ok: false, error: "A User's agents need the user they belong to (x-mindstone-user-id) and their role (x-mindstone-user-role).", code: "user_required" });
  // An agent's data (#531) is for a signed User identity only (#394). The identity check before this route already
  // refuses a user named without a valid signature. Should it ever let one through, it is refused again here before
  // any lookup. When no owner key results (no user named, or no role header sent; a blank role header counts as
  // sent), the line above answers 400 user_required. Otherwise a request without a verified request-scope signature
  // gets 401 identity_signature_required below.
  if (dataRoute && !deps.signedRequest(req)) {
    const refusal = identityRefusal("identity_signature_required");
    return deps.sendJson(res, refusal.status, { ok: false, error: refusal.error, code: refusal.code });
  }
  const ownerKey = caller.ownerKey;
  // Ids and the owner key only, never a name, a purpose or a memory (design §4.4).
  const audit = (event: Record<string, unknown>) => deps.audit(paths.dataDir, { userId: caller.userId, ownerKey, ...event });
  const refuse = (status: number, body: { error: string; code: string; field?: string }, agentId?: string): void => {
    audit({ action: "refused", status, reason: body.code, method: req.method, ...(agentId ? { agentId } : {}) });
    deps.sendJson(res, status, { ok: false, ...body });
  };
  const notFound = (agentId: string): void => {
    audit({ action: "refused", status: 404, reason: "agent_unavailable", method: req.method, agentId: agentId.slice(0, 64) });
    deps.sendJson(res, 404, deps.agentUnavailableBody);
  };
  /** An index or folder write that couldn't be made safely, or the index lock that couldn't be had: readable, never a host path. */
  const storeFailed = (error: unknown, agentId?: string): void => {
    if (error instanceof UserAgentStoreError && error.code === "identity_unwritable") return refuse(503, { error: "This agent's files can't be changed right now. Ask your administrator to check the gateway host.", code: "agent_files_unavailable" }, agentId);
    if (error instanceof UserAgentStoreError) return refuse(503, { error: "Your agents can't be changed right now: the agents folder on the gateway host isn't as expected. Ask your administrator to check it.", code: "agents_unavailable" }, agentId);
    if (error instanceof Error && /is locked$/.test(error.message)) return refuse(503, { error: "Another change to the agents is in progress. Try again in a moment.", code: "busy" }, agentId);
    throw error;
  };
  /**
   * The rest of a removal, once the record is marked removed (the first DELETE, or the owner's retry): its pending
   * proposals are withdrawn (rejected, with the reason), the background work already running in its store is waited
   * for, then its own folder is removed and, last, its entry. If work still runs, or the folder can't be removed, the
   * agent stays removed for everyone and the answer says to send the removal again, or, when the agents folder holds
   * its name only in another case or spelling, that the entry must be moved on the gateway host first.
   */
  const finishRemoval = async (agentId: string): Promise<void> => {
    // One removal of an agent at a time: a second request for the same agent waits for the first's outcome.
    const running = removalsRunning.get(agentId);
    if (running) {
      const finished = await running;
      audit({ action: "user_agent_removed", agentId, finished, joined: true });
      return finished ? deps.sendJson(res, 200, { ok: true, removed: agentId }) : deps.sendJson(res, 202, { ok: true, removed: agentId, finished: false, error: removalUnfinishedText(paths.dataDir, agentId) });
    }
    const work = (async () => {
      // The turns and background jobs already holding its store are waited for first; anything that starts now finds it gone.
      const drained = await deps.drainStore(agentId, REMOVAL_DRAIN_MS);
      const withdrawn = await withdrawProposals(agentId, ownerKey, deps.withWriteLock);
      if (!drained) return { finished: false, withdrawn };
      return { finished: removeFolderAndEntry(paths.dataDir, agentId), withdrawn };
    })();
    // A second request waits for this outcome; a failure here reads as not finished (never an unhandled rejection).
    removalsRunning.set(agentId, work.then((outcome) => outcome.finished, () => false));
    let outcome: { finished: boolean; withdrawn: number };
    try {
      outcome = await work;
    } catch (error) {
      return storeFailed(error, agentId);
    } finally {
      removalsRunning.delete(agentId);
    }
    audit({ action: "user_agent_removed", agentId, finished: outcome.finished, withdrawn: outcome.withdrawn });
    if (!outcome.finished) {
      deps.sendJson(res, 202, { ok: true, removed: agentId, finished: false, error: removalUnfinishedText(paths.dataDir, agentId) });
      return;
    }
    deps.sendJson(res, 200, { ok: true, removed: agentId });
  };

  if (dataRoute) {
    // The sink first, before any parameter is read: every agent this caller can't use gets the same 404 bytes.
    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });
    if (!data.ok) return notFound(dataRoute.agentId);
    const refused = (status: number, body: { error: string; code: string }): RouteAnswer => {
      audit({ action: "refused", status, reason: body.code, method: req.method, agentId: dataRoute.agentId });
      return { status, body: { ok: false, ...body } };
    };
    const answer = await dataRoute.run(data.store, dataRoute.params, { req, res, url, config, configPath, deps, caller, dataDir: paths.dataDir, audit, refused });
    if (answer.sent) return;
    if (answer.status === 404 && answer.body === deps.agentUnavailableBody) return notFound(dataRoute.agentId);
    // Ids and the owner key only (design §4.4), with the agent the event was in.
    if (answer.audit) audit({ ...answer.audit, agentId: dataRoute.agentId });
    deps.sendJson(res, answer.status, answer.body);
    return;
  }

  if (route === "/user/agents" && req.method === "GET") {
    const details = await deps.modelDetails(config);
    // The caller's removals that haven't finished, so they can be finished (DELETE again) after a reload.
    const removing = readUserAgentIndex(paths.dataDir).removing.filter((entry) => entry.ownerKey === ownerKey).map((entry) => ({ id: entry.id, name: entry.name, status: "removing" as const }));
    deps.sendJson(res, 200, { ok: true, agents: ownedAgents(config, caller, paths.dataDir).map((agent) => viewOf(agent, details)), removing });
    return;
  }

  if (route === "/user/agents/options" && req.method === "GET") {
    const choices = await userModelChoices(config, installModelAllowlist(config), (model) => deps.modelAvailable(config, model));
    const details = await deps.modelDetails(config);
    const max = maxAgentsPerUser(config);
    const index = readUserAgentIndex(paths.dataDir);
    const count = index.agents.filter((agent) => agent.ownerKey === ownerKey).length + index.removing.filter((entry) => entry.ownerKey === ownerKey).length;
    const remaining = Math.max(0, max - count);
    const models = choices.ok ? choices.models.map((id) => ({ id, provider: details.get(id)?.provider ?? id.split("/")[0]!, ...(details.get(id)?.contextWindowTokens ? { contextWindowTokens: details.get(id)!.contextWindowTokens } : {}) })) : [];
    const defaultModel = config?.routing?.defaultModel;
    deps.sendJson(res, 200, {
      ok: true,
      models,
      defaultModelForNew: choices.ok ? (defaultModel && choices.models.includes(defaultModel) ? defaultModel : choices.models[0]) : null,
      rankedRecallDefault: isAutoRecallEnabled(config),
      limits: { max, remaining },
      canCreate: choices.ok && remaining > 0,
      ...(!choices.ok ? { reason: choices.error, code: choices.code } : remaining === 0 ? { reason: limitText(count), code: "limit_reached" } : {}),
      nameRule: USER_AGENT_NAME_RULE,
      modelNote: "This choice is permanent for this agent.",
    });
    return;
  }

  if (route === "/user/agents" && req.method === "POST") {
    const body = await deps.readBody(req, res);
    if (!body) return;
    const nameProblem = userAgentNameProblem(body.name);
    if (nameProblem) return refuse(422, { error: nameProblem, code: "name_invalid", field: "name" });
    const purpose = body.purpose ?? "";
    const purposeProblem = agentDescriptionProblem(purpose);
    if (purposeProblem) return refuse(422, { error: `The purpose ${purposeProblem}.`, code: "purpose_invalid", field: "purpose" });
    if (body.rankedRecall !== undefined && typeof body.rankedRecall !== "boolean") return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" });
    const choices = await userModelChoices(config, installModelAllowlist(config), (model) => deps.modelAvailable(config, model));
    if (!choices.ok) return refuse(503, { error: choices.error, code: choices.code, field: "model" });
    if (typeof body.model === "string" && namesAnAgent(body.model)) return refuse(422, { error: AGENT_ID_NOT_MODEL_TEXT, code: "model_not_allowed", field: "model" });
    if (typeof body.model !== "string" || !choices.models.includes(body.model)) return refuse(422, { error: modelNotAllowedText(choices.models), code: "model_not_allowed", field: "model" });
    let created;
    try {
      created = createUserAgent(paths.dataDir, {
        ownerKey,
        name: (body.name as string).trim(),
        description: (purpose as string).trim(),
        model: body.model,
        // Ranked Recall is on for every new agent unless the Admin turned auto recall off for the install (memory.autoRecall), or the owner says.
        rankedRecall: typeof body.rankedRecall === "boolean" ? body.rankedRecall : isAutoRecallEnabled(config),
        maxPerOwner: maxAgentsPerUser(config),
        configAgentIds: configAgentIds(config),
      });
    } catch (error) {
      return storeFailed(error);
    }
    if (!created.ok && created.code === "limit_reached") return refuse(409, { error: limitText(created.count), code: "limit_reached" });
    if (!created.ok && created.code === "record_invalid") return refuse(422, { error: RECORD_INVALID_TEXT, code: "record_invalid", field: "model" });
    if (!created.ok) return refuse(409, { error: "You already have an agent with that name. Choose another name.", code: "name_taken", field: "name" });
    audit({ action: "user_agent_created", agentId: created.record.id });
    deps.sendJson(res, 201, { ok: true, agent: viewOf(created.record, await deps.modelDetails(config)) });
    return;
  }

  // Teams (#491): the caller's own link, made with a one-time code they send to the bot in a Teams 1:1 chat. Only
  // 1:1 chats go to the caller's agent; group chats and channels stay on the connector's agent.
  if (route === "/user/teams/link-code" || route === "/user/teams/link") {
    const userId = caller.userId!; // an owner key is made from a user id
    const role: TeamsLinkRole = caller.role === "admin" ? "admin" : "user";
    // #786: the request signature's time, so an older request never changes a newer role (teams-links.ts).
    const identity = forwardedIdentityOf(req);
    const signedAt = identity.state === "signed" && identity.scope === "request" ? identity.ts : undefined;
    try {
      if (route === "/user/teams/link-code") {
        if (req.method !== "POST") return refuse(405, { error: "This route takes POST.", code: "method_not_allowed" });
        const issued = issueTeamsLinkCode(paths.dataDir, { userId, role, signedAt });
        if (!issued.ok) return refuse(429, { error: TEAMS_CODE_RATE_LIMITED_TEXT, code: "rate_limited" });
        audit({ action: "teams_link_code_issued" });
        // Shown once, to this caller: never kept on the way.
        res.setHeader("Cache-Control", "no-store");
        deps.sendJson(res, 200, { ok: true, code: issued.code, expiresAt: issued.expiresAt });
        return;
      }
      if (req.method === "GET") {
        // The role the Console signed now: the default agent follows a promote or a demote.
        refreshTeamsLinkRole(paths.dataDir, userId, role, signedAt);
        const link = teamsLinkOfUser(paths.dataDir, userId);
        const owned = ownedAgents(config, caller, paths.dataDir).sort((a, b) => a.createdAt.localeCompare(b.createdAt));
        deps.sendJson(res, 200, {
          ok: true,
          linked: Boolean(link),
          // Which Teams account it is: its display name when it linked.
          ...(link ? { linkedAt: link.linkedAt, source: link.source, ...(link.senderLabel ? { linkedAs: link.senderLabel } : {}) } : {}),
          // null: the default, which is defaultAgentId (null there: the connector's agent).
          agentId: link?.agentId ?? null,
          // false: the chosen agent was removed or isn't the caller's any more, so Teams answers that it isn't available.
          agentAvailable: !link?.agentId || owned.some((agent) => agent.id === link.agentId),
          defaultAgentId: teamsDefaultAgentId(role, owned) ?? null,
          // An Admin's first choice is the connector's agent, as before linking.
          choices: [...(role === "admin" ? [{ id: null, name: "The install's agent" }] : []), ...owned.map((agent) => ({ id: agent.id, name: agent.name }))],
          chats: "direct",
          // true: the Admin reviews Teams replies before they're sent, so this person's Teams messages go to the
          // shared agent, not their own, until that policy is off.
          repliesReviewed: deps.teamsRepliesReviewed(config),
          // The Teams conversation whose classification level the caller can reset (#531), on which of their agents:
          // set when classification is on, the link has a Teams 1:1 conversation, the agent Teams uses (the chosen
          // one, else the default) is the caller's own, and Teams replies aren't held for approval (then the shared
          // agent answers, and the person's own conversation isn't the one in use). null otherwise.
          levelReset: deps.teamsRepliesReviewed(config) ? null : teamsLevelResetOf(link, owned, role, deps.classificationOn(config)),
        });
        return;
      }
      if (req.method === "PUT") {
        const body = await deps.readBody(req, res);
        if (!body) return;
        const agentId = body.agentId;
        if (agentId !== null && typeof agentId !== "string") return refuse(422, { error: "Send agentId: one of your agents, or null for the default.", code: "agent_invalid", field: "agentId" });
        if (typeof agentId === "string") {
          // The turn's owner check: one answer for an agent that is missing, removed or someone else's.
          const owned = claimsUserAgent(agentId) ? deps.agentStore(agentId, config, caller) : undefined; // teams agent
          if (!owned?.ok || !owned.record) return notFound(agentId);
        }
        if (!setTeamsLinkAgent(paths.dataDir, userId, agentId ?? undefined)) return refuse(404, { error: TEAMS_NOT_LINKED_TEXT, code: "not_linked" });
        refreshTeamsLinkRole(paths.dataDir, userId, role, signedAt);
        audit({ action: "teams_link_agent_set", agentId: agentId ?? null });
        deps.sendJson(res, 200, { ok: true, agentId: agentId ?? null });
        return;
      }
      if (req.method === "DELETE") {
        const removed = removeTeamsLinksOfUser(paths.dataDir, userId);
        audit({ action: "teams_unlinked", removed });
        deps.sendJson(res, 200, { ok: true, removed });
        return;
      }
      return refuse(405, { error: "This route takes GET, PUT or DELETE.", code: "method_not_allowed" });
    } catch (error) {
      if (error instanceof TeamsLinksError) return refuse(503, { error: TEAMS_LINKS_FAILED_TEXT, code: "teams_links_unavailable" });
      throw error;
    }
  }

  const match = /^\/user\/agents\/([^/]+)(?:\/(approvals)(?:\/([^/]+)\/(approve|reject))?)?$/.exec(route);
  if (!match || route === "/user/agents/options") {
    if (route === "/user/agents" || route === "/user/agents/options") return refuse(405, { error: route === "/user/agents" ? "This route takes GET or POST." : "This route takes GET.", code: "method_not_allowed" });
    return deps.sendJson(res, 404, NOT_FOUND);
  }
  const id = match[1]!;
  const approvals = match[2] === "approvals";
  const approvalId = match[3];
  const decision = match[4] as "approve" | "reject" | undefined;

  if (!approvals && req.method === "PATCH") {
    const owned = claimsUserAgent(id) ? deps.agentStore(id, config, caller) : undefined; // patch
    if (!owned?.ok || !owned.record) return notFound(id);
    const body = await deps.readBody(req, res);
    if (!body) return;
    if (Object.hasOwn(body, "model")) return refuse(403, { error: MODEL_FIXED_TEXT, code: "model_fixed", field: "model" }, id);
    if (Object.hasOwn(body, "confirmModelChange")) return refuse(403, { error: ADMIN_ONLY_TEXT, code: "admin_only", field: "model" }, id);
    const ifMatch = strongIfMatch(req);
    if (!ifMatch) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);
    if (body.name !== undefined) {
      const problem = userAgentNameProblem(body.name);
      if (problem) return refuse(422, { error: problem, code: "name_invalid", field: "name" }, id);
    }
    if (body.purpose !== undefined) {
      const problem = agentDescriptionProblem(body.purpose);
      if (problem) return refuse(422, { error: `The purpose ${problem}.`, code: "purpose_invalid", field: "purpose" }, id);
    }
    if (body.rankedRecall !== undefined && typeof body.rankedRecall !== "boolean") return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" }, id);
    if (body.name === undefined && body.purpose === undefined && body.rankedRecall === undefined) return refuse(422, { error: "Send what to change: name, purpose or rankedRecall.", code: "nothing_to_change" }, id);
    type PatchOutcome = { kind: "gone" } | { kind: "stale" } | { kind: "name_taken" } | { kind: "updated"; record: UserAgentRecord; fields: string[] };
    let outcome: PatchOutcome;
    try {
      // The agent is found again under the lock, by id: an id is its owner's for good (never given to another owner).
      outcome = updateUserAgentIndex<PatchOutcome>(paths.dataDir, (draft) => {
        const current = draft.agents.find((agent) => agent.id === id);
        if (!current) return { result: { kind: "gone" as const }, write: false };
        if (userAgentEtag(current) !== ifMatch) return { result: { kind: "stale" as const }, write: false };
        const name = typeof body.name === "string" ? body.name.trim() : current.name;
        if (name !== current.name && draft.agents.some((agent) => agent.id !== id && agent.ownerKey === current.ownerKey && userAgentNameKey(agent.name) === userAgentNameKey(name))) return { result: { kind: "name_taken" as const }, write: false };
        const description = typeof body.purpose === "string" ? body.purpose.trim() : current.description;
        const rankedRecall = typeof body.rankedRecall === "boolean" ? body.rankedRecall : current.rankedRecall;
        const fields = [...(name !== current.name ? ["name"] : []), ...(description !== current.description ? ["purpose"] : []), ...(rankedRecall !== current.rankedRecall ? ["rankedRecall"] : [])];
        const record: UserAgentRecord = { ...current, name, description, rankedRecall, updatedAt: new Date().toISOString() };
        // A User agent's identity is its name and purpose: IDENTITY.md is written whole in the same locked step as the
        // record, so the turn's prompt follows every change, in order. A file that can't be written refuses the change.
        if (fields.includes("name") || fields.includes("purpose")) {
          try {
            writeUserAgentIdentity(owned.paths.agentRoot, name, description);
          } catch {
            throw new UserAgentStoreError("identity_unwritable");
          }
        }
        // Only the fields a User sets change; every other field of the entry (the #395/#397/#398 lists) is kept.
        draft.entries = draft.entries.map((entry) => ((entry as { id?: unknown } | null)?.id === id ? { ...(entry as Record<string, unknown>), name, description, rankedRecall, updatedAt: record.updatedAt } : entry));
        return { result: { kind: "updated" as const, record, fields }, write: true };
      });
    } catch (error) {
      return storeFailed(error, id);
    }
    if (outcome.kind === "gone") return notFound(id);
    if (outcome.kind === "stale") return refuse(412, { error: "The agent changed since you read it. Reload and try again.", code: "stale" }, id);
    if (outcome.kind === "name_taken") return refuse(409, { error: "You already have an agent with that name. Choose another name.", code: "name_taken", field: "name" }, id);
    audit({ action: "user_agent_updated", agentId: id, fields: outcome.fields });
    deps.sendJson(res, 200, { ok: true, agent: viewOf(outcome.record, await deps.modelDetails(config)) });
    return;
  }

  if (!approvals && req.method === "DELETE") {
    const owned = claimsUserAgent(id) ? deps.agentStore(id, config, caller) : undefined; // delete
    if (!owned?.ok || !owned.record) {
      // A removal of the caller's own agent that started and couldn't finish (marked removed): sending it again finishes it.
      const unfinished = claimsUserAgent(id) && readUserAgentIndex(paths.dataDir).removing.some((entry) => entry.id === id && entry.ownerKey === ownerKey);
      if (!unfinished) return notFound(id);
      return finishRemoval(id);
    }
    const ifMatch = strongIfMatch(req);
    if (!ifMatch) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);
    if (deps.storeBusy(id)) return refuse(409, { error: "This agent is answering a message. Try again when it finishes.", code: "running" }, id);
    let outcome: "gone" | "stale" | "marked";
    try {
      // First the record is marked removed, under the lock: from then on every turn, route and background job finds the
      // agent gone (a job not yet started is dropped), and its id stays taken until the removal finishes.
      outcome = updateUserAgentIndex<"gone" | "stale" | "marked">(paths.dataDir, (draft) => {
        const current = draft.agents.find((agent) => agent.id === id);
        if (!current) return { result: "gone" as const, write: false };
        if (userAgentEtag(current) !== ifMatch) return { result: "stale" as const, write: false };
        draft.entries = draft.entries.map((entry) => ((entry as { id?: unknown } | null)?.id === id ? { ...(entry as Record<string, unknown>), removed: true, removedAt: new Date().toISOString() } : entry));
        return { result: "marked" as const, write: true };
      });
    } catch (error) {
      return storeFailed(error, id);
    }
    if (outcome === "gone") return notFound(id);
    if (outcome === "stale") return refuse(412, { error: "The agent changed since you read it. Reload and try again.", code: "stale" }, id);
    return finishRemoval(id);
  }

  if (approvals && !approvalId && req.method === "GET") {
    const owned = claimsUserAgent(id) ? deps.agentStore(id, config, caller) : undefined; // approvals list
    if (!owned?.ok || !owned.record) return notFound(id);
    const all = url.searchParams.get("all") === "1";
    // This agent's memory proposals, its owner's only (approval records carry both since part a).
    const actions = new ApprovalStore().list().filter((action) => ownersApproval(action, ownerKey, id) && (all || action.status === "pending"));
    deps.sendJson(res, 200, { ok: true, actions: actions.map(approvalView) });
    return;
  }

  if (approvals && approvalId && decision && req.method === "POST") {
    const owned = claimsUserAgent(id) ? deps.agentStore(id, config, caller) : undefined; // approvals decide
    if (!owned?.ok || !owned.record) return notFound(id);
    const body = await deps.readBody(req, res);
    if (!body) return;
    if (decision === "approve" && body.force !== undefined && typeof body.force !== "boolean") return refuse(400, { error: "Force is true or false.", code: "force_invalid", field: "force" }, id);
    if (decision === "reject" && body.note !== undefined && (typeof body.note !== "string" || body.note.length > 2000)) return refuse(400, { error: "A note is text of at most 2000 characters.", code: "note_invalid", field: "note" }, id);
    const store = new ApprovalStore();
    const action = store.get(approvalId, (entry) => ownersApproval(entry, ownerKey, id));
    if (!action) {
      audit({ action: "refused", status: 404, reason: "approval_unavailable", method: req.method, agentId: id });
      return deps.sendJson(res, 404, APPROVAL_UNAVAILABLE);
    }
    const onDecision = (decided: ProposedAction, outcome: "approved" | "rejected", detail: string) => {
      // The note goes to the agent's own conversation, in its own store.
      if (decided.sessionKey) {
        appendTranscriptEntry({
          sessionKey: decided.sessionKey,
          agentId: id,
          role: "event",
          text: `approval ${outcome}: ${decided.kind} ${decided.id}: ${detail} (from the Console)`,
          metadata: { event: "approval_decided", approvalId: decided.id, kind: decided.kind, decision: outcome },
        }, { paths: owned.paths });
      }
      audit({ action: `user_approval_${outcome}`, agentId: id, approvalId: decided.id, kind: decided.kind });
    };
    try {
      if (decision === "approve") {
        const result = await deps.withWriteLock(() => approveProposedAction(store, checkApprovable(store, action.id, { ownerKey }), {
          decidedBy: `console:${caller.userId}`,
          // Into this agent's own memory folder, never through a link.
          memoryDir: owned.paths.memoryDir,
          memoryNoLinks: true,
          force: body.force === true,
          onDecision,
        }));
        // Searchable now, in the agent's own store.
        if (result.kind === "memory_write" && result.outcome === "approved") deps.indexMemoryNow(config, owned.paths);
        deps.sendJson(res, 200, { ok: true, result: { outcome: result.outcome, kind: result.kind } });
      } else {
        const rejected = await deps.withWriteLock(() => rejectProposedAction(store, action.id, {
          decidedBy: `console:${caller.userId}`,
          note: typeof body.note === "string" && body.note.trim() ? body.note.trim() : undefined,
          onDecision,
          ownerKey,
        }));
        deps.sendJson(res, 200, { ok: true, action: approvalView(rejected) });
      }
    } catch (error) {
      if (!(error instanceof ApprovalActionError)) throw error;
      refuse(error.status, { error: error.publicMessage, code: error.code }, id);
    }
    return;
  }

  if (approvals) return refuse(405, { error: approvalId ? "This route takes POST." : "This route takes GET.", code: "method_not_allowed" }, id);
  return refuse(405, { error: "This route takes PATCH or DELETE.", code: "method_not_allowed" }, id);
}

/** A User agent's memory proposal, for its owner: this owner's, this agent's, a memory write. */
function ownersApproval(action: ProposedAction, ownerKey: string, agentId: string): boolean {
  return action.ownerKey === ownerKey && action.agentId === agentId && action.kind === "memory_write";
}

function approvalView(action: ProposedAction): Record<string, unknown> {
  return {
    id: action.id,
    kind: action.kind,
    status: action.status,
    summary: action.summary,
    ...(action.createdAt ? { createdAt: action.createdAt } : {}),
    ...(action.decidedAt ? { decidedAt: action.decidedAt } : {}),
    ...(action.memory ? { memory: { path: action.memory.path, content: action.memory.content } } : {}),
  };
}

/** How long a removal waits for the background work already running in the agent's store (a decision model's answer). */
const REMOVAL_DRAIN_MS = 30_000;

const REMOVAL_UNFINISHED_TEXT = "The agent is removed, but its files couldn't all be removed yet. Send the removal again to finish it.";

/** An unfinished removal whose name the agents folder holds only in another case or spelling: sending it again can't finish it. */
const REMOVAL_BLOCKED_TEXT = "The agent is removed, but the agents folder on the gateway host has an entry of the same name in another case or spelling, so its files can't be removed. Ask your administrator to move that entry, then send this removal once more to finish it (the gateway also finishes it when it next starts).";

/** What an unfinished removal's answer says: to send it again, unless an entry of another case or spelling blocks it (agentFolder). */
function removalUnfinishedText(dataDir: string, agentId: string): string {
  const left = agentFolder(join(dataDir, "agents"), agentId);
  return !left.ok && left.reason === "case_twin" ? REMOVAL_BLOCKED_TEXT : REMOVAL_UNFINISHED_TEXT;
}

/** The removals running in this process, by agent id: a second request for one waits for it (whether it finished). */
const removalsRunning = new Map<string, Promise<boolean>>();

/** Every pending proposal of this agent's (whatever its kind), its owner's, rejected with the reason. How many. */
async function withdrawProposals(agentId: string, ownerKey: string, withWriteLock: UserApiDeps["withWriteLock"]): Promise<number> {
  const store = new ApprovalStore();
  let withdrawn = 0;
  for (const action of store.list()) {
    if (action.status !== "pending" || action.ownerKey !== ownerKey || action.agentId !== agentId) continue;
    try {
      await withWriteLock(() => rejectProposedAction(store, action.id, { decidedBy: "system:agent-removed", note: "its agent was removed", ownerKey }));
      withdrawn += 1;
    } catch {
      // Decided meanwhile: nothing left to withdraw.
    }
  }
  return withdrawn;
}

/**
 * The agent's own folder removed (a link in its place as a link; a folder that isn't where its id says, or an entry of
 * another case, is left), then, once nothing of that name is left in the agents folder in any case (agentFolder), its
 * entry. Whether the removal finished. Throws only for the index's own errors.
 */
function removeFolderAndEntry(dataDir: string, agentId: string): boolean {
  try {
    removeUserAgentFolder(dataDir, agentId);
  } catch {
    // Left for the retry (and the doctor names it).
  }
  const left = agentFolder(join(dataDir, "agents"), agentId);
  if (left.ok || left.reason !== "missing") return false;
  updateUserAgentIndex(dataDir, (draft) => {
    draft.entries = draft.entries.filter((entry) => (entry as { id?: unknown } | null)?.id !== agentId);
    return { result: undefined, write: true };
  });
  return true;
}

/**
 * At gateway start (Users' agents on): every removal a previous run couldn't finish is finished, since no turn or job
 * holds a store in a new process. Its pending proposals are withdrawn too. Each one is audited before anything is done:
 * when the audit log can't be written, that removal is left pending (for the next start or the owner's retry), said once
 * in the gateway's log, and the start goes on. One that still can't finish is left the same way (the doctor names its folder).
 */
export function finishRemovalsAtStart(dataDir: string, audit: (dataDir: string, event: Record<string, unknown>) => void): void {
  let removing: ReadonlyArray<{ id: string; ownerKey: string }>;
  try {
    removing = readUserAgentIndex(dataDir).removing;
  } catch {
    return;
  }
  let auditFailureLogged = false;
  for (const entry of removing) {
    void (async () => {
      try {
        audit(dataDir, { action: "user_agent_removal_finishing", agentId: entry.id, ownerKey: entry.ownerKey, atStart: true });
      } catch {
        if (!auditFailureLogged) {
          auditFailureLogged = true;
          console.warn("[mindstone] the admin audit log can't be written, so unfinished removals of Users' agents are left pending until it can (the next start, or the owner's retry)");
        }
        return;
      }
      const withdrawn = await withdrawProposals(entry.id, entry.ownerKey, (work) => Promise.resolve(work())).catch(() => 0);
      let finished = false;
      try {
        finished = removeFolderAndEntry(dataDir, entry.id);
      } catch {
        finished = false;
      }
      try {
        audit(dataDir, { action: "user_agent_removed", agentId: entry.id, ownerKey: entry.ownerKey, finished, withdrawn, atStart: true });
      } catch {
        // Recorded as finishing above; the outcome line is best effort.
      }
    })();
  }
}
