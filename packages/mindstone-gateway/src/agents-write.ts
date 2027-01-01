/**
 * The Agents page's write routes (#534, #674): `POST /admin/agents`, `PATCH` and `DELETE /admin/agents/<id>`.
 *
 * - Admins only: the admin gate runs before these routes, as for the read routes (agents-api.ts), whose shapes these
 *   share. Refusals are `{ ok: false, error, code, field? }`; a multi-field one adds `errors`.
 * - Each write runs under the admin write lock, in this order: the body is read; the config is read (`503
 *   config_unreadable` when it doesn't load); the agent's strong etag (PATCH and DELETE); the fields; the new id (POST);
 *   `validateMindStoneConfig`; the advanced-settings check; the write; the audit line (ids only).
 * - The advanced-settings check covers the paths the request's own fields change, by the same table as the raw config
 *   routes (admin-api.ts SAFE_SETTINGS). The only paths it leaves out are the gateway's own bookkeeping, each written
 *   only with a value the gateway builds and each one widening nothing: a new agent's `identityPath` and `userPath`;
 *   `routing.nonOwnerAgents` when it narrows ("Admins only", filled the first time from every other agent); and on a
 *   removal, the agent's entry and its id in every list. "Everyone" is decided by the `access` field, never by whether
 *   a path changed, and always needs the permission.
 * - Talking to other agents is written as the agents' own `delegation.askable` and `delegation.mayAsk` (free, as on the
 *   raw route), never as `routing.delegation.*`.
 */
import { lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import {
  agentDescriptionProblem,
  agentFolder,
  agentFolderIn,
  agentIdCaseTwin,
  agentIdentityText,
  agentIdentityTextProblem,
  agentIdentityTitlePath,
  agentNameKey,
  agentNameProblem,
  agentSetting,
  agentsFolder,
  AGENT_IDENTITY_TEXT_MAX_CHARS,
  hasUserAgentIdPrefix,
  isReservedAgentId,
  mayAddressAgent,
  readRemovedAgentsRecord,
  removedAgentsPath,
  resolveAgentFile,
  validateMindStoneConfig,
  writeAgentIdentityScaffold,
  writeAgentIdentityTitle,
  writeFileAtomicSync,
  type IdentityTitleProblem,
  type MindStoneConfig,
  type RemovedAgentEntry,
} from "@mindstone-agent/core";
import { changedPaths, isAdvancedChange, MODEL_NOT_ALLOWED_TEXT } from "./admin-api.js";
import {
  blockedBy,
  buildAgentViews,
  connectorAgentId,
  listedAgentIds,
  nameOf,
  talksOf,
  type AdminAgentsContext,
  type AdminAgentsDeps,
  type AgentView,
  type PairReasonCode,
  withDelegationOpen,
} from "./agents-api.js";
import { canonicalAgentId, delegateAgentsForTurn } from "./delegate.js";

/** What the write routes take from the gateway (index.ts), so this module never imports it. */
export type AdminAgentsWriteDeps = Pick<AdminAgentsDeps, "sendJson" | "modelListing" | "running" | "configUnreadableText"> & {
  /** The admin API's body reader: a JSON object, or undefined after it answered 400. */
  readBody: (req: IncomingMessage, res: ServerResponse) => Promise<Record<string, unknown> | undefined>;
  /** The admin write lock (one admin write at a time). */
  writeLock: <T>(work: () => T | Promise<T>) => Promise<T>;
  /**
   * Per-agent sandboxes (#396, CL5): after an agent is removed, the gateway's sweep and a retain, before the route
   * answers (called under the write lock). Absent when per-agent mode isn't installed.
   */
  sandboxAfterRemoval?: () => Promise<void>;
  /** The config file as it is now. */
  readConfig: () => { config?: MindStoneConfig; error?: string };
  /** Write the config atomically (through a linked config to its target). */
  writeConfig: (next: MindStoneConfig) => void;
  /** Whether the advanced-settings permission is granted now. */
  advancedSettings: () => boolean;
  /** One line of the admin audit log; the caller adds the user. */
  audit: (event: Record<string, unknown>) => void;
  /** Why an agent's own persona can't be used, for this config, or undefined. */
  personaProblem: (config: MindStoneConfig | undefined) => (personaId: string) => string | undefined;
  /** Where the gateway records that an agent's identity formation has started. */
  formationMarkerPath: (agentId: string) => string;
};

type Json = Record<string, unknown>;
/** A refusal. Each entry of `errors` names the setting (`path`) and, where the Console has an input for it, the `field`. */
type Refusal = { status: number; code: string; error: string; field?: string; errors?: Array<{ field?: string; path?: string; error: string }> };

class Refused extends Error {
  constructor(readonly refusal: Refusal) {
    super(refusal.code);
  }
}

function refuse(status: number, code: string, error: string, field?: string, errors?: Refusal["errors"]): never {
  throw new Refused({ status, code, error, ...(field ? { field } : {}), ...(errors ? { errors } : {}) });
}

// --- Texts (every refusal a person may read) ---

export const MODEL_LOCKED_TEXT = "This agent's model was chosen when it was created. Use Change model to change it.";
const ETAG_REQUIRED_TEXT = "Send the etag read with the agent (If-Match).";
const STALE_TEXT = "The agent changed since you read it. Reload and try again.";
const NOT_FOUND_TEXT = "There is no agent with that id here.";
const NAME_TAKEN_TEXT = "Another agent already has that name. Choose another name.";
const IDENTITY_OUTSIDE_TEXT = "This agent's identity file is set on the gateway host; rename it there.";
/** Why a rename can't write the identity file, one sentence for each reason. */
function identityProblemText(id: string, reason: IdentityTitleProblem): string {
  if (reason === "no_identity_file") return `This agent has no identity file set; set agents.${id}.identityPath on the gateway host.`;
  if (reason === "folder_missing") return `This agent's identity folder doesn't exist, so its name can't be written. Make the folder on the gateway host, or remove the agent and make it again on the Agents page.`;
  return IDENTITY_OUTSIDE_TEXT;
}
/** The refusal for an agent whose id differs from another's only in letter case: neither's files can be told apart. */
function caseTwinText(id: string, twin: string): string {
  return `The agent ids "${id}" and "${twin}" differ only in letter case, so on a disk that ignores case they share one folder. The Agents page won't rename or remove either; rename one in the config on the gateway host.`;
}
const IDENTITY_INVALID_TEXT = `The identity must be { "mode": "starter", "text": "..." } with at most ${AGENT_IDENTITY_TEXT_MAX_CHARS.toLocaleString("en-US")} characters of text (line breaks and tabs, but no other control or invisible characters), or { "mode": "formation" }.`;
const PAIR_NEEDS_SWITCH_TEXT = "Turn on \"Talks to other agents\" for both agents first.";
const PAIR_SET_BY_INSTALL_TEXT = "The install's list of agents that can be asked (routing.delegation.agents) limits this pair. That list is changed in advanced settings, not here.";
const RUNNING_TEXT = "This agent is answering now. Try again when it finishes.";
const ADVANCED_TEXT = "Opening an agent to everyone needs the advanced-settings permission.";
const CREATE_FIELDS = ["name", "purpose", "model", "persona", "access", "talks", "pairs", "askSelf", "identity"] as const;
const PATCH_FIELDS = ["name", "purpose", "model", "confirmModelChange", "persona", "access", "talks", "pairs", "confirmOneWay", "askSelf"] as const;
/** Settings the gateway sets itself: never taken from a request. */
const HOST_SET_FIELDS = ["identityPath", "userPath"];

// --- Small helpers ---

function isObject(value: unknown): value is Json {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function clone<T>(value: T): T {
  return JSON.parse(JSON.stringify(value ?? {})) as T;
}

/** The strong etag a PATCH or DELETE was sent with; undefined when it is missing, "*", or weak. */
function strongIfMatch(req: IncomingMessage): string | undefined {
  const raw = req.headers["if-match"];
  const value = (Array.isArray(raw) ? raw[0] : raw)?.trim();
  if (!value || value === "*" || /(^|,)\s*W\//i.test(value)) return undefined;
  return value;
}

/** A field named in the body at any depth that only the gateway sets (`identityPath`, `userPath`), or undefined. */
function hostSetField(value: unknown, depth = 0): string | undefined {
  if (depth > 8 || !value || typeof value !== "object") return undefined;
  for (const [key, inner] of Object.entries(value as Json)) {
    if (HOST_SET_FIELDS.includes(key)) return key;
    const found = hostSetField(inner, depth + 1);
    if (found) return found;
  }
  return undefined;
}

function within(root: string, path: string): boolean {
  const rel = relative(root, path);
  return rel !== "" && rel !== ".." && !rel.startsWith(`..${sep}`) && !isAbsolute(rel);
}

// --- Ids ---

const SLUG = /^[a-z0-9][a-z0-9-]{0,39}$/;
/** The most `agent-<n>` ids a create tries for a name with no letters or digits. */
const AGENT_N_MAX = 1000;
const AGENTS_FOLDER_UNREADABLE_TEXT = "The agents folder on the gateway host can't be read, so a new agent's id can't be checked. Fix the folder on the host.";
/** The create's note when the owner profile it would share can't be given to a new agent. */
function noProfileText(connectorId: string): string {
  return `The new agent has no owner profile (USER.md): ${connectorId.slice(0, 64)}'s USER.md path is outside its folder (an absolute path or one with ..) or names a folder in agents/ spelled another way. Set the new agent's userPath on the gateway host.`;
}
const NO_FREE_AGENT_N_TEXT = `No free agent-<n> id is left (up to agent-${AGENT_N_MAX}). Choose a name with letters or digits.`;

/** A slug from a name: lower-case letters, digits and hyphens, at most 40 characters; undefined when the name gives none. */
export function slugFromName(name: string): string | undefined {
  const slug = name
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+/, "")
    .slice(0, 40)
    .replace(/-+$/, "");
  return SLUG.test(slug) ? slug : undefined;
}

/**
 * What a new id may not take: every config key and the default agent's id, lower-cased; and any id the agents folder
 * already has an entry for, found by the shared lookup on one listing of it (agentFolderIn): an entry of that exact
 * name, or one the disk opens under it although it is stored under another spelling (letter case, normalization form,
 * or a name the disk folds, such as "ſ" for "s"). An agents folder that is there but can't be listed refuses the create
 * (`409 id_taken`): no new id can be checked against it.
 */
function takenIds(config: MindStoneConfig, configPath: string): { has: (id: string) => boolean } {
  const taken = new Set(Object.keys(config.agents ?? {}).map((id) => id.toLowerCase()));
  const defaultId = config.routing?.defaultAgentId;
  if (typeof defaultId === "string") taken.add(defaultId.toLowerCase());
  const root = agentsFolder(configPath);
  let names: string[] = [];
  try {
    names = readdirSync(root);
  } catch (error) {
    // No agents folder yet: no folder is taken. Any other failure (no permission, `agents` a file) checks nothing.
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") refuse(409, "id_taken", AGENTS_FOLDER_UNREADABLE_TEXT, "name");
  }
  // "missing" is the only answer that leaves the id free: an entry of it, a twin and an unreadable one all take it.
  return { has: (id) => taken.has(id.toLowerCase()) || (() => { const found = agentFolderIn(root, names, id); return found.ok || found.reason !== "missing"; })() };
}

/** A new agent's id, from its name (#534 §3.1 step 5). */
export function deriveAgentId(name: string, taken: { has: (id: string) => boolean }): string {
  const slug = slugFromName(name);
  if (slug) {
    if (hasUserAgentIdPrefix(slug)) refuse(422, "reserved_id", `That name makes the id "${slug}", and ids starting "ua-" are kept for Users' agents. Choose another name.`, "name");
    if (isReservedAgentId(slug)) refuse(422, "reserved_id", `That name makes the id "${slug}", which the Agents page uses as a route. Choose another name.`, "name");
    if (taken.has(slug)) refuse(409, "id_taken", `That name makes the id "${slug}", which another agent or a folder in agents/ already has. Choose another name.`, "name");
    return slug;
  }
  // Bounded, so a create never runs on without end (it holds the admin write lock).
  for (let n = 1; n <= AGENT_N_MAX; n += 1) {
    const id = `agent-${n}`;
    if (!taken.has(id)) return id;
  }
  refuse(409, "id_taken", NO_FREE_AGENT_N_TEXT, "name");
}

// --- Who may use it (routing.nonOwnerAgents) ---

/**
 * Write who may use an agent. "Admins only" narrows: the list is filled the first time with every other agent (so
 * Users keep exactly the agents they had), or the id is taken out. "Everyone" widens: the id is added (with the list
 * unset, on a new agent, the list is filled with every agent). `widens` says whether this needs the permission.
 */
export function writeAccess(config: MindStoneConfig, id: string, wanted: "admins" | "everyone", creating: boolean): { widens: boolean } {
  const routing = (config.routing ??= {}) as Json;
  const agents = config.agents ?? {};
  const list: unknown = routing.nonOwnerAgents;
  const names = Array.isArray(list) && list.every((entry) => typeof entry === "string") ? (list as string[]) : undefined;
  if (wanted === "admins") {
    if (list === undefined) routing.nonOwnerAgents = Object.keys(agents).filter((key) => key !== id);
    else if (names) routing.nonOwnerAgents = names.filter((entry) => entry !== id);
    return { widens: false };
  }
  if (list === undefined) {
    if (!creating) return { widens: false };
    routing.nonOwnerAgents = Object.keys(agents); return { widens: true };
  }
  if (names?.includes(id)) return { widens: false };
  routing.nonOwnerAgents = [...(names ?? []), id];
  return { widens: true };
}

// --- Talking to other agents (agents.<id>.delegation.askable and .mayAsk) ---

function sameAgent(config: MindStoneConfig, a: string, b: string): boolean {
  return canonicalAgentId(config, a) === canonicalAgentId(config, b);
}

function otherAgents(config: MindStoneConfig, id: string): string[] {
  return listedAgentIds(config).filter((other) => !sameAgent(config, other, id));
}

/** The agent's own delegation block, made an object (a malformed one is replaced: it read as off). */
function delegationOf(config: MindStoneConfig, id: string): Json {
  const entry = config.agents![id] as unknown as Json;
  if (!isObject(entry.delegation)) entry.delegation = {};
  return entry.delegation as Json;
}

/** Who the agent may ask, as a turn reads it: "all", or a list (a malformed value lists nobody). */
function mayAskOf(config: MindStoneConfig, id: string): "all" | string[] {
  const value = agentSetting(config, id, "delegation");
  if (value === undefined || value === null) return "all";
  if (!isObject(value)) return [];
  const mayAsk = value.mayAsk;
  if (mayAsk === undefined || mayAsk === "all") return "all";
  return Array.isArray(mayAsk) && mayAsk.every((entry) => typeof entry === "string") ? [...(mayAsk as string[])] : [];
}

/** The ids a list may name: the agents' keys, `default` and the default agent (as the config's own check counts them). */
function knownIds(config: MindStoneConfig): Set<string> {
  const ids = new Set<string>(["default", ...Object.keys(config.agents ?? {})]);
  const defaultId = config.routing?.defaultAgentId;
  if (typeof defaultId === "string") ids.add(defaultId);
  return ids;
}

/** A list as a write leaves it: without ids that name no agent (an agent removed by hand), so they never block a save. */
function known(config: MindStoneConfig, list: readonly string[]): string[] {
  const ids = knownIds(config);
  return list.filter((entry) => ids.has(entry));
}

function names(config: MindStoneConfig, list: readonly string[], id: string): boolean {
  return list.some((entry) => sameAgent(config, entry, id));
}

/** Take `id` out of `from`'s explicit list, if it has one naming it. Returns whether it changed. */
function dropFromList(config: MindStoneConfig, from: string, id: string): boolean {
  const list = mayAskOf(config, from);
  if (list === "all" || !names(config, list, id)) return false;
  delegationOf(config, from).mayAsk = known(config, list.filter((entry) => !sameAgent(config, entry, id)));
  return true;
}

/** Add `id` to `to`'s explicit list ("all" stays "all"). Returns whether it changed. */
function addToList(config: MindStoneConfig, to: string, id: string): boolean {
  const list = mayAskOf(config, to);
  if (list === "all" || names(config, list, id)) return false;
  delegationOf(config, to).mayAsk = known(config, [...list, id]);
  return true;
}

/**
 * Whether an agent can take pairs: others may ask it (`askable` absent or true, in a well-formed delegation). A list
 * emptied by pair changes doesn't stop it: an agent whose pairs are all off is still switched on.
 */
export function pairable(config: MindStoneConfig, id: string): boolean {
  const value = agentSetting(config, id, "delegation");
  if (value === undefined || value === null) return true;
  return isObject(value) && (value.askable === undefined || value.askable === true);
}

/** Switch off: nobody asks it, it asks nobody, and it leaves every other agent's explicit list (#534, ruling Q5). */
export function switchOff(config: MindStoneConfig, id: string): string[] {
  const own = delegationOf(config, id);
  own.askable = false;
  own.mayAsk = [];
  return otherAgents(config, id).filter((other) => dropFromList(config, other, id));
}

/**
 * Switch on: back to a fresh agent's default (askable, asks every agent), and added to the explicit list of every agent
 * that can take pairs. Pairs turned off before it went off are not remembered: each pair with such an agent comes back
 * on, unless the install's list (routing.delegation.agents) limits it.
 */
export function switchOn(config: MindStoneConfig, id: string): string[] {
  const own = delegationOf(config, id);
  own.askable = true;
  own.mayAsk = "all";
  return otherAgents(config, id).filter((other) => pairable(config, other) && addToList(config, other, id));
}

/** Pair off: each leaves the other's list; an "all" becomes the explicit list of the other agents. */
export function pairOff(config: MindStoneConfig, a: string, b: string): void {
  for (const [from, to] of [[a, b], [b, a]] as const) {
    const list = mayAskOf(config, from);
    const explicit = list === "all" ? otherAgents(config, from) : list;
    if (list === "all" || names(config, explicit, to)) delegationOf(config, from).mayAsk = known(config, explicit.filter((entry) => !sameAgent(config, entry, to)));
  }
}

/** Pair on: each joins the other's explicit list ("all" stays "all"). */
export function pairOn(config: MindStoneConfig, a: string, b: string): void {
  addToList(config, a, b);
  addToList(config, b, a);
}

/** A new agent joins every explicit list of an agent that can take pairs, so it pairs with each of them. */
export function joinOnCreate(config: MindStoneConfig, id: string): string[] {
  return otherAgents(config, id).filter((other) => pairable(config, other) && addToList(config, other, id));
}

/** A pair's state, read with the turn's own rule (both directions, an owner's turn, the install-wide gate open). */
export function pairStateOf(config: MindStoneConfig, a: string, b: string): { state: "on" | "off" | "one-way"; reasonCode?: PairReasonCode } {
  const open = withDelegationOpen(config);
  const asks = (from: string, to: string) => delegateAgentsForTurn(open, "owner", from, () => true).includes(canonicalAgentId(config, to));
  const out = asks(a, b);
  const back = asks(b, a);
  if (out && back) return { state: "on" };
  if (!out && !back) return { state: "off" };
  return { state: "one-way", reasonCode: (out ? blockedBy(config, b, a) : blockedBy(config, a, b)).reasonCode };
}

/** Whether the install's list (routing.delegation.agents) leaves out either agent of a pair. */
function installListLimits(config: MindStoneConfig, a: string, b: string): boolean {
  const listed: unknown = config.routing?.delegation?.agents;
  if (listed === undefined) return false;
  const ids = Array.isArray(listed) && listed.every((entry) => typeof entry === "string") ? (listed as string[]) : [];
  return !names(config, ids, a) || !names(config, ids, b);
}

// --- Removing an agent from the config ---

/** The list without the id; a list left empty stays `[]` (unset would mean every agent). */
function withoutId(list: readonly string[], id: string): string[] {
  return list.filter((entry) => entry !== id);
}

/**
 * Take an agent out of the config: its entry whole, and its id from `routing.nonOwnerAgents`,
 * `routing.delegation.agents` and every agent's `delegation.mayAsk` (#545 item 2). An emptied list is written as
 * `[]`, never removed: unset means "every agent" for all three.
 */
export function removeAgentEverywhere(config: MindStoneConfig, id: string): void {
  delete config.agents![id];
  const routing = config.routing as Json | undefined;
  const isNames = (value: unknown): value is string[] => Array.isArray(value) && value.every((entry) => typeof entry === "string");
  // The remaining agents' lists keep only ids that still name an agent; routing's lists lose only this one.
  if (routing && isNames(routing.nonOwnerAgents)) routing.nonOwnerAgents = withoutId(routing.nonOwnerAgents, id);
  const delegation = routing?.delegation;
  if (isObject(delegation) && isNames(delegation.agents)) delegation.agents = withoutId(delegation.agents, id);
  for (const entry of Object.values(config.agents ?? {})) {
    const own = (entry as unknown as Json | undefined)?.delegation;
    if (isObject(own) && isNames(own.mayAsk)) own.mayAsk = known(config, withoutId(own.mayAsk, id));
  }
}

// --- The advanced-settings check ---

/**
 * The paths a write changes that need the advanced-settings permission: each one the table makes advanced, except the
 * gateway's own bookkeeping (`exempt`), plus `routing.nonOwnerAgents` when the `access` field widens it.
 */
function advancedPaths(current: MindStoneConfig, next: MindStoneConfig, exempt: (path: string) => boolean, widens: boolean): string[] {
  const advanced = changedPaths(current, next).filter((path) => !exempt(path) && isAdvancedChange(path, next, current));
  if (widens && !advanced.includes("routing.nonOwnerAgents")) advanced.push("routing.nonOwnerAgents");
  return advanced;
}

// --- Field checks shared by create and change ---

function checkPurpose(value: unknown): string {
  const problem = agentDescriptionProblem(value);
  if (problem) refuse(422, "purpose_invalid", `The purpose ${problem}.`, "purpose");
  return (value as string).trim();
}

function checkName(value: unknown): string {
  const problem = agentNameProblem(value);
  if (problem) refuse(422, "name_invalid", problem, "name");
  return (value as string).trim();
}

function checkPersona(config: MindStoneConfig, value: unknown, personaProblem: AdminAgentsWriteDeps["personaProblem"]): string | null {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string") refuse(422, "persona_unknown", "The persona must be a persona's id, or null for none.", "persona");
  const problem = personaProblem(config)(value);
  if (problem) refuse(422, "persona_unknown", `That persona can't be used: ${problem}.`, "persona");
  return value;
}

function checkBoolean(body: Json, field: string): boolean | undefined {
  const value = body[field];
  if (value === undefined) return undefined;
  if (typeof value !== "boolean") refuse(422, "field_invalid", `${field} is true or false.`, field);
  return value;
}

function checkPairIds(config: MindStoneConfig, id: string, value: unknown, field: string): string[] {
  if (value === undefined) return [];
  if (!Array.isArray(value) || !value.every((entry) => typeof entry === "string") || value.length > 256) refuse(422, "field_invalid", `${field} is a list of agent ids.`, "pairs");
  const listed = listedAgentIds(config);
  for (const other of value as string[]) {
    if (!listed.includes(other) || sameAgent(config, other, id)) refuse(422, "delegate_unknown", `There is no other agent with the id "${other}".`, "pairs");
  }
  return [...new Set(value as string[])];
}

/** The models the form offers (the options rule): on the install's list, with a configured provider. */
async function offeredModels(config: MindStoneConfig, context: AdminAgentsContext, deps: AdminAgentsWriteDeps): Promise<Set<string>> {
  const listing = await deps.modelListing(config, config.routing?.pi?.agentDir ?? context.paths.piAgentDir);
  const configured = new Set(listing.providers.filter((provider) => provider.configured).map((provider) => provider.id));
  return new Set(listing.models.filter((model) => model.allowed && configured.has(model.provider)).map((model) => model.id));
}

function checkModel(value: unknown, offered: ReadonlySet<string>): string {
  if (typeof value !== "string" || !offered.has(value)) refuse(422, "model_not_allowed", MODEL_NOT_ALLOWED_TEXT, "model");
  return value;
}

function checkUnknownFields(body: Json, allowed: readonly string[]): void {
  const host = hostSetField(body);
  if (host) refuse(422, "host_only", `${host} is set by the gateway, never in a request.`, host);
  const unknown = Object.keys(body).find((key) => !allowed.includes(key));
  if (unknown) refuse(422, "field_invalid", `${unknown} isn't a field of this route. It takes: ${allowed.join(", ")}.`, unknown);
}

function nameTaken(views: ReadonlyArray<Pick<AgentView, "id" | "name">>, name: string, except?: string): boolean {
  const key = agentNameKey(name);
  return views.some((view) => view.id !== except && agentNameKey(view.name) === key);
}

// --- Renaming an agent: one rule set for the page (PATCH) and a name change approved from chat (#543) ---

const NAME_CHANGED_TEXT = (name: string) => `This agent was renamed to ${name} after the agent proposed this. Reject this card, or ask the agent again.`;
export const AGENT_GONE_TEXT = "This agent isn't on the Agents page any more, so its name can't be changed. Reject this card.";

/**
 * The checks a rename of a configured agent takes, read now (the page's PATCH and an approved name change, #543): with
 * `expectedName`, the agent is still one the page lists (`agent_gone`) and its name is still that one, the stand-in
 * counted, and with `expectedIsPlaceholder` still the stand-in or not as it was (`name_changed`). Then, unless the name
 * is the agent's own name now (no change, never refused), the name rule (`name_invalid`); unique among the agents in
 * any case (`name_taken`); not one of a case-twin pair (`case_twin`); an identity file the page may write
 * (`identity_host_set`). Returns the trimmed name, or undefined when it is already the agent's own (nothing to write).
 */
function checkConfiguredRename(context: AdminAgentsContext, config: MindStoneConfig, id: string, value: unknown, options: { expectedName?: string; expectedIsPlaceholder?: boolean } = {}): string | undefined {
  if (options.expectedName !== undefined && (!listedAgentIds(config).includes(id) || isReservedAgentId(id))) refuse(409, "agent_gone", AGENT_GONE_TEXT);
  const names = listedAgentIds(config).map((other) => ({ id: other, ...nameOf(config, context.configPath, other) }));
  const current = names.find((entry) => entry.id === id) ?? { id, ...nameOf(config, context.configPath, id) };
  // Bound to the name and to whether it is the stand-in: a page rename to the stand-in's exact text is still a change.
  if (options.expectedName !== undefined && (current.name !== options.expectedName || (options.expectedIsPlaceholder !== undefined && current.nameIsPlaceholder !== options.expectedIsPlaceholder))) refuse(409, "name_changed", NAME_CHANGED_TEXT(current.name), "name");
  // The agent's own name sent again is no change, whatever rule it predates: an existing name never blocks a save.
  if (typeof value === "string" && value.trim() === current.name && !current.nameIsPlaceholder) return undefined;
  const name = checkName(value);
  if (nameTaken(names, name, id)) refuse(409, "name_taken", NAME_TAKEN_TEXT, "name");
  const twin = agentIdCaseTwin(config, id);
  if (twin !== undefined) refuse(409, "case_twin", caseTwinText(id, twin), "name");
  const where = agentIdentityTitlePath(context.configPath, (config.agents?.[id] as unknown as Json | undefined)?.identityPath);
  if (!where.ok) refuse(422, "identity_host_set", identityProblemText(id, where.reason), "name");
  return name;
}

/** Write a checked rename's title through the shared title writer; returns how to put the file back. */
function writeConfiguredRename(context: AdminAgentsContext, config: MindStoneConfig, id: string, name: string): () => void {
  const written = writeAgentIdentityTitle({ configPath: context.configPath, identityPath: (config.agents?.[id] as unknown as Json | undefined)?.identityPath, name });
  if (!written.ok) refuse(422, "identity_host_set", identityProblemText(id, written.reason), "name");
  return written.undo;
}

/**
 * Rename a configured agent (#543): the page's checks (checkConfiguredRename) then its title writer, nothing else (no
 * config, no other file). The caller holds the admin write lock, the one the page's writes take. Throws a refusal
 * (refusalOf reads it); returns how to put the file back.
 */
export function renameConfiguredAgent(context: AdminAgentsContext, config: MindStoneConfig, id: string, name: unknown, options: { expectedName?: string; expectedIsPlaceholder?: boolean } = {}): { undo: () => void; changed: boolean } {
  const checked = checkConfiguredRename(context, config, id, name, options);
  if (checked === undefined) return { undo: () => undefined, changed: false };
  return { undo: writeConfiguredRename(context, config, id, checked), changed: true };
}

/** A refusal thrown by these routes' checks, as `{ status, code, error }`; undefined for any other error. */
export function refusalOf(error: unknown): { status: number; code: string; error: string } | undefined {
  return error instanceof Refused ? { status: error.refusal.status, code: error.refusal.code, error: error.refusal.error } : undefined;
}

function validate(next: MindStoneConfig, current: MindStoneConfig): void {
  let issues: string[];
  try {
    issues = validateMindStoneConfig(next, { before: current });
  } catch {
    issues = ["the new config has a value of the wrong type"];
  }
  if (issues.length > 0) refuse(422, "invalid", `The change doesn't validate: ${issues[0]}`, undefined, issues.map((issue) => ({ error: issue })));
}

function checkAdvanced(advanced: string[], deps: AdminAgentsWriteDeps): void {
  if (advanced.length > 0 && !deps.advancedSettings()) {
    refuse(403, "advanced", ADVANCED_TEXT, "access", advanced.map((path) => ({ field: "access", path, error: "needs the advanced-settings permission" })));
  }
}

// --- Removed agents (every turn entry point reads them, #675) ---

type RemovedAgent = RemovedAgentEntry;

/** Where removed configured agents are recorded (core's removedAgentsPath, kept here for this module's importers). */
export { removedAgentsPath };

/** The record's entries; one that can't be read gives none (the next removal writes a new record). */
function readRemovedAgents(dataDir: string): RemovedAgent[] {
  const record = readRemovedAgentsRecord(dataDir);
  return record.ok ? record.entries : [];
}

/** Write the removed agents' record; a failure is told, never thrown (the write it follows has happened). */
function writeRemovedAgents(dataDir: string, entries: RemovedAgent[]): string | undefined {
  try {
    const path = removedAgentsPath(dataDir);
    mkdirSync(dirname(path), { recursive: true });
    writeFileAtomicSync(path, `${JSON.stringify(entries, null, 2)}\n`, 0o600);
    return undefined;
  } catch {
    return "The record of removed agents (admin/removed-agents.json) couldn't be written.";
  }
}

// --- Moving a removed agent's files ---

/** A file's or folder's identity on its disk (device and inode, links followed); undefined when it can't be read. */
function diskIdentity(path: string): string | undefined {
  try {
    const stat = statSync(path, { bigint: true });
    return `${stat.dev}:${stat.ino}`;
  } catch {
    return undefined;
  }
}

/**
 * Whether a file is `folder` or anywhere below it; true when the folder can't be read (so nothing is moved). Decided by
 * the disk's own identity of each folder (device and inode), never by spelling: Linux's realpath(3) keeps the case a
 * name is given in, even in a casefold folder. Two walks, either one enough:
 * - the folders the path itself names, each looked up as named (links followed): a link in the folder to a file or a
 *   folder elsewhere, or a folder in it that can't be searched, is still in it;
 * - the path's real path once links are followed (or its folder's, when the file doesn't exist): a link elsewhere
 *   into the folder is in it.
 */
function isInFolder(folder: string, path: string): boolean {
  const identity = diskIdentity(folder);
  if (identity === undefined) return true;
  for (let at = resolve(path); ; at = dirname(at)) {
    if (diskIdentity(at) === identity) return true;
    if (dirname(at) === at) break;
  }
  let real: string;
  try {
    real = realpathSync.native(path);
  } catch {
    try {
      real = realpathSync.native(dirname(path));
    } catch {
      return false;
    }
  }
  for (let at = real; ; at = dirname(at)) {
    if (diskIdentity(at) === identity) return true;
    if (dirname(at) === at) return false;
  }
}

/**
 * Move a removed agent's own files out of the way, to `agents/.removed/<id>-<time>/`: its folder `agents/<id>/` (only
 * that folder, found by its exact name on disk (agentFolder), only when it is a real folder directly in the agents
 * folder once links are followed, and holds no other agent's identity or user file), and its identity-formation record
 * (also by its exact name). An entry the disk opens under the id but stores under another spelling is another
 * folder's: it stays, and so does a file anywhere else, whoever's path names it. Whether another agent's file is in
 * the folder is decided by the disk's identity of the folder (isInFolder), so its path spelled in another case is still
 * seen to be in it.
 */
function moveRemovedFiles(configPath: string, id: string, remaining: MindStoneConfig, markerPath: string): { identity: "moved" | "left" | "none"; note?: string } {
  const root = agentsFolder(configPath);
  const destination = join(root, ".removed", `${id}-${new Date().toISOString().replace(/[:.]/g, "-")}`);
  const notes: string[] = [];
  let identity: "moved" | "left" | "none" = "none";
  const found = agentFolder(root, id);
  const folder = found.ok ? found.path : join(root, id);
  let stat: ReturnType<typeof lstatSync> | undefined;
  if (found.ok) {
    try {
      stat = lstatSync(folder);
    } catch {
      stat = undefined;
    }
  } else if (found.reason !== "missing") {
    identity = "left";
    notes.push(`agents/${id}/ was left in place: the agents folder has an entry stored under another spelling of that name (another letter case or form), or can't be read.`);
  }
  if (stat) {
    let movable = stat.isDirectory() && !stat.isSymbolicLink();
    if (movable) {
      try {
        const realRoot = realpathSync.native(root);
        const realFolder = realpathSync.native(folder);
        movable = within(realRoot, realFolder) && dirname(realFolder) === realRoot && diskIdentity(folder) !== undefined;
      } catch {
        movable = false;
      }
    }
    if (movable) {
      for (const [other, entry] of Object.entries(remaining.agents ?? {})) {
        for (const kind of ["identity", "user"] as const) {
          // Where each remaining agent's file is (core's resolveAgentFile), whatever its verdict: a file in this
          // folder keeps it, refused or not, compared by the folder's identity on the disk.
          const file = resolveAgentFile({ configPath, agentId: other, agent: entry, kind });
          if (!file.ok && file.reason === "unset") continue;
          if (isInFolder(folder, file.path)) movable = false;
        }
      }
    }
    if (movable) {
      mkdirSync(dirname(destination), { recursive: true });
      renameSync(folder, destination);
      identity = "moved";
    } else {
      identity = "left";
      notes.push(`agents/${id}/ was left in place: it is a link, isn't a folder directly in agents/, or holds another agent's file.`);
    }
  }
  // The record by its exact name too: on a disk that ignores case, another agent's record answers to this one's.
  let markerExists = false;
  try {
    markerExists = agentFolder(dirname(markerPath), basename(markerPath)).ok && lstatSync(markerPath).isFile();
  } catch {
    markerExists = false;
  }
  if (markerExists) {
    try {
      mkdirSync(destination, { recursive: true });
      renameSync(markerPath, join(destination, "identity-formation.json"));
    } catch {
      notes.push("Its identity-formation record was left in place.");
    }
  }
  return { identity, ...(notes.length ? { note: notes.join(" ") } : {}) };
}

// --- The routes ---

function viewFor(views: readonly AgentView[], id: string): AgentView {
  const view = views.find((entry) => entry.id === id);
  if (!view) refuse(404, "not_found", NOT_FOUND_TEXT);
  return view;
}

function readCurrent(deps: AdminAgentsWriteDeps): MindStoneConfig {
  const loaded = deps.readConfig();
  if (loaded.error) refuse(503, "config_unreadable", deps.configUnreadableText);
  return clone(loaded.config ?? {}) as MindStoneConfig;
}

function contextWith(context: AdminAgentsContext, config: MindStoneConfig): AdminAgentsContext {
  return { ...context, config, configError: false };
}

/** The agent's id in `/admin/agents/<id>`: one it lists and can put in a path, else not found. */
function agentIdFromPath(url: URL, config: MindStoneConfig): string {
  let id: string;
  try {
    id = decodeURIComponent(url.pathname.slice("/admin/agents/".length));
  } catch {
    refuse(404, "not_found", NOT_FOUND_TEXT);
  }
  if (!listedAgentIds(config).includes(id) || isReservedAgentId(id)) refuse(404, "not_found", NOT_FOUND_TEXT);
  return id;
}

async function create(body: Json, context: AdminAgentsContext, deps: AdminAgentsWriteDeps): Promise<{ status: number; body: Json; audit: Json }> {
  const current = readCurrent(deps);
  checkUnknownFields(body, CREATE_FIELDS);
  const name = checkName(body.name);
  const purpose = checkPurpose(body.purpose ?? "");
  const offered = await offeredModels(current, context, deps);
  const model = checkModel(body.model, offered);
  const persona = checkPersona(current, body.persona, deps.personaProblem);
  const access = body.access ?? "admins";
  if (access !== "admins" && access !== "everyone") refuse(422, "field_invalid", "access is \"admins\" or \"everyone\".", "access");
  const talks = checkBoolean(body, "talks");
  const askSelf = checkBoolean(body, "askSelf");
  if (body.pairs !== undefined && (!isObject(body.pairs) || Object.keys(body.pairs).some((key) => key !== "off"))) refuse(422, "field_invalid", "pairs on a new agent is { off: [agent ids] }.", "pairs");
  const identity = body.identity;
  const identityOk = isObject(identity)
    && ((identity.mode === "formation" && Object.keys(identity).every((key) => key === "mode"))
      || (identity.mode === "starter" && typeof identity.text === "string" && !agentIdentityTextProblem(identity.text) && Object.keys(identity).every((key) => key === "mode" || key === "text")));
  if (!identityOk) refuse(422, "identity_invalid", IDENTITY_INVALID_TEXT, "identity");
  const before = await buildAgentViews(contextWith(context, current), deps);
  if (nameTaken(before.views, name)) refuse(409, "name_taken", NAME_TAKEN_TEXT, "name");
  const off = checkPairIds(current, "", isObject(body.pairs) ? body.pairs.off : undefined, "pairs.off");
  // Making an agent never rewrites another agent's own list without its confirm: a pair with an agent that can't take
  // pairs (askable false) is that agent's own setting, changed only by a deliberate PATCH. Checked before any write.
  for (const other of off) if (!pairable(current, other)) refuse(409, "pair_needs_switch", `${other} doesn't take pairs (its askable is false), so a pair with it is its own setting; change it on ${other}, not here.`, "pairs");
  const id = deriveAgentId(name, takenIds(current, context.configPath));

  const next = clone(current);
  const connectorId = connectorAgentId(next);
  const connectorEntry = next.agents?.[connectorId] as unknown as Json | undefined;
  // The owner profile a new agent shares is the connectors' agent's USER.md, judged by the one resolver (#674, core's
  // resolveAgentFile). One outside that agent's folder (an absolute path, or one with ..) or in a folder in agents/ spelled
  // another way is never written into a new agent: it gets no owner profile, and the answer's note says why.
  const shared = resolveAgentFile({ configPath: context.configPath, agentId: connectorId, agent: connectorEntry, kind: "user" });
  const sharable = shared.ok && !shared.outside;
  const userPath = sharable && typeof connectorEntry?.userPath === "string" && connectorEntry.userPath ? connectorEntry.userPath : undefined;
  const profileNote = sharable || (!shared.ok && shared.reason === "unset") ? undefined : noProfileText(connectorId);
  next.agents = {
    ...(next.agents ?? {}),
    [id]: {
      id,
      identityPath: `agents/${id}/IDENTITY.md`,
      ...(userPath ? { userPath } : {}),
      defaultModel: model,
      ...(purpose ? { description: purpose } : {}),
      ...(persona ? { persona } : {}),
    },
  };
  const { widens } = writeAccess(next, id, access as "admins" | "everyone", true);
  let touched: string[] = [];
  if (talks === false) touched = switchOff(next, id);
  else {
    touched = joinOnCreate(next, id);
    for (const other of off) pairOff(next, id, other);
  }
  if (askSelf !== undefined) delegationOf(next, id).askSelf = askSelf;

  validate(next, current);
  const exempt = (path: string) => path === `agents.${id}.identityPath` || path === `agents.${id}.userPath` || (access === "admins" && path === "routing.nonOwnerAgents");
  checkAdvanced(advancedPaths(current, next, exempt, widens), deps);

  let made: { folder: string } | undefined;
  try {
    made = writeAgentIdentityScaffold({
      configPath: context.configPath,
      agentId: id,
      name,
      purpose,
      identity: (identity as Json).mode === "starter" ? { mode: "starter", text: agentIdentityText((identity as Json).text as string) } : { mode: "formation" },
    });
  } catch {
    refuse(409, "id_taken", `The folder agents/${id}/ can't be made for the new agent. Choose another name.`, "name");
  }
  try {
    deps.writeConfig(next);
  } catch (error) {
    rmSync(made!.folder, { recursive: true, force: true });
    throw error;
  }
  const removed = readRemovedAgents(context.paths.dataDir);
  const note = removed.some((entry) => entry.id === id) ? writeRemovedAgents(context.paths.dataDir, removed.filter((entry) => entry.id !== id)) : undefined;
  const after = await buildAgentViews(contextWith(context, next), deps);
  return {
    status: 201,
    body: { ok: true, agent: viewFor(after.views, id), ...(note || profileNote ? { note: [profileNote, note].filter(Boolean).join(" ") } : {}) },
    audit: { action: "agent_created", agentId: id, model, access, talks: talks !== false, identityMode: (identity as Json).mode, ...(persona ? { persona } : {}), ...(touched.length ? { touched } : {}) },
  };
}

async function change(req: IncomingMessage, body: Json, url: URL, context: AdminAgentsContext, deps: AdminAgentsWriteDeps): Promise<{ status: number; body: Json; audit: Json[] }> {
  const current = readCurrent(deps);
  const id = agentIdFromPath(url, current);
  const ifMatch = strongIfMatch(req);
  if (!ifMatch) refuse(428, "etag_required", ETAG_REQUIRED_TEXT);
  const before = await buildAgentViews(contextWith(context, current), deps);
  const view = viewFor(before.views, id);
  if (view.etag !== ifMatch) refuse(412, "stale", STALE_TEXT);

  checkUnknownFields(body, PATCH_FIELDS);
  if (!["name", "purpose", "model", "persona", "access", "talks", "pairs", "askSelf"].some((field) => body[field] !== undefined)) {
    refuse(422, "nothing_to_change", "Send what to change: name, purpose, model, persona, access, talks, pairs or askSelf.");
  }
  const next = clone(current);
  const entry = next.agents![id] as unknown as Json;
  const fields: string[] = [];
  const touched = new Set<string>();
  let rename: string | undefined;
  let modelChange: { from: unknown; to: string } | undefined;

  const confirmModelChange = checkBoolean(body, "confirmModelChange");
  if (body.model !== undefined) {
    if (confirmModelChange !== true) refuse(409, "model_locked", MODEL_LOCKED_TEXT, "model");
    const model = checkModel(body.model, await offeredModels(current, context, deps));
    if (entry.defaultModel !== model) {
      modelChange = { from: entry.defaultModel ?? null, to: model };
      entry.defaultModel = model;
    }
  } else if (confirmModelChange !== undefined) {
    refuse(422, "field_invalid", "confirmModelChange goes with model.", "confirmModelChange");
  }
  if (body.name !== undefined) {
    // The shared rename checks (an approved name change from chat runs the same ones, #543).
    const name = checkConfiguredRename(context, current, id, body.name);
    if (name !== undefined) {
      rename = name;
      fields.push("name");
    }
  }
  if (body.purpose !== undefined) {
    const purpose = checkPurpose(body.purpose);
    const was = entry.description;
    if (purpose) entry.description = purpose;
    else delete entry.description;
    if (was !== entry.description) fields.push("purpose");
  }
  if (body.persona !== undefined) {
    const persona = checkPersona(current, body.persona, deps.personaProblem);
    const was = entry.persona;
    if (persona) entry.persona = persona;
    else delete entry.persona;
    if (was !== entry.persona) fields.push("persona");
  }
  let widens = false;
  let narrowsAccess = false;
  if (body.access !== undefined) {
    const access = body.access;
    if (access !== "admins" && access !== "everyone" && access !== "always") refuse(422, "field_invalid", "access is \"admins\" or \"everyone\".", "access");
    if (access !== view.access) {
      if (view.access === "always") refuse(409, "is_default", "Anyone can use the default agent, and that can't be changed.", "access");
      if (access === "always") refuse(422, "field_invalid", "access is \"admins\" or \"everyone\".", "access");
      widens = writeAccess(next, id, access as "admins" | "everyone", false).widens;
      narrowsAccess = access === "admins";
      fields.push("access");
    }
  }
  const talks = checkBoolean(body, "talks");
  const confirmOneWay = checkBoolean(body, "confirmOneWay") === true;
  if (talks !== undefined) {
    const state = talksOf(next, id).state;
    if (talks && state !== "on") {
      if (state === "config" && !confirmOneWay) refuse(409, "one_way_confirm", `This agent's switch is set in the config: ${talksOf(next, id).reason ?? ""} Turning it on makes it the same both ways. Confirm to save.`, "talks");
      for (const other of switchOn(next, id)) touched.add(other);
      fields.push("talks");
    } else if (!talks && state !== "off") {
      for (const other of switchOff(next, id)) touched.add(other);
      fields.push("talks");
    }
  }
  if (body.pairs !== undefined) {
    if (!isObject(body.pairs) || Object.keys(body.pairs).some((key) => key !== "on" && key !== "off")) refuse(422, "field_invalid", "pairs is { on: [agent ids], off: [agent ids] }.", "pairs");
    const on = checkPairIds(next, id, body.pairs.on, "pairs.on");
    const off = checkPairIds(next, id, body.pairs.off, "pairs.off");
    if (on.some((other) => off.includes(other))) refuse(422, "field_invalid", "An agent can't be in both pairs.on and pairs.off.", "pairs");
    for (const other of on) {
      if (!pairable(next, id) || !pairable(next, other)) refuse(409, "pair_needs_switch", PAIR_NEEDS_SWITCH_TEXT, "pairs");
      if (installListLimits(next, id, other)) refuse(409, "pair_set_by_install", PAIR_SET_BY_INSTALL_TEXT, "pairs");
      const pair = pairStateOf(next, id, other);
      if (pair.state === "on") continue;
      if (pair.state === "one-way" && !confirmOneWay) refuse(409, "one_way_confirm", `The pair with ${other} is one-way, set in the config. Turning it on makes it the same both ways. Confirm to save.`, "pairs");
      pairOn(next, id, other);
      touched.add(other);
      if (!fields.includes("pairs")) fields.push("pairs");
    }
    for (const other of off) {
      const pair = pairStateOf(next, id, other);
      if (pair.state === "off") continue;
      if (pair.state === "one-way" && !confirmOneWay) refuse(409, "one_way_confirm", `The pair with ${other} is one-way, set in the config. Turning it off makes it the same both ways. Confirm to save.`, "pairs");
      pairOff(next, id, other);
      touched.add(other);
      if (!fields.includes("pairs")) fields.push("pairs");
    }
  }
  const askSelf = checkBoolean(body, "askSelf");
  if (askSelf !== undefined) {
    const own = agentSetting(next, id, "delegation");
    if ((isObject(own) ? own.askSelf : undefined) !== askSelf) {
      delegationOf(next, id).askSelf = askSelf;
      fields.push("askSelf");
    }
  }

  const configChanged = JSON.stringify(next) !== JSON.stringify(current);
  if (configChanged) {
    validate(next, current);
    checkAdvanced(advancedPaths(current, next, (path) => narrowsAccess && path === "routing.nonOwnerAgents", widens), deps);
  }
  let undoRename = () => undefined as void;
  if (rename !== undefined) undoRename = writeConfiguredRename(context, current, id, rename);
  if (configChanged) {
    try {
      deps.writeConfig(next);
    } catch (error) {
      // The rename and the config change are one write: the identity file goes back as it was. A failure to put it
      // back never takes the place of the save's own error (that one is what the request failed on); it is added to
      // that error as a note, so the admin audit's "failed" line records both.
      try {
        undoRename();
      } catch (undoError) {
        if (error instanceof Error) error.message = `${error.message} (note: the identity file's new title couldn't be put back: ${undoError instanceof Error ? undoError.message : String(undoError)})`;
      }
      throw error;
    }
  }
  const after = await buildAgentViews(contextWith(context, next), deps);
  const audit: Json[] = [];
  if (fields.length > 0) audit.push({ action: "agent_updated", agentId: id, fields, ...(touched.size ? { touched: [...touched].filter((other) => other !== id) } : {}) });
  if (modelChange) audit.push({ action: "agent_model_changed", agentId: id, from: modelChange.from, to: modelChange.to });
  return { status: 200, body: { ok: true, agent: viewFor(after.views, id) }, audit };
}

async function remove(req: IncomingMessage, url: URL, context: AdminAgentsContext, deps: AdminAgentsWriteDeps): Promise<{ status: number; body: Json; audit: Json }> {
  const current = readCurrent(deps);
  const id = agentIdFromPath(url, current);
  const ifMatch = strongIfMatch(req);
  if (!ifMatch) refuse(428, "etag_required", ETAG_REQUIRED_TEXT);
  const before = await buildAgentViews(contextWith(context, current), deps);
  const view = viewFor(before.views, id);
  if (view.etag !== ifMatch) refuse(412, "stale", STALE_TEXT);
  if (id === "default") refuse(409, "is_default", "The default agent can't be removed.");
  if (id === connectorAgentId(current) || id === current.routing?.defaultAgentId) refuse(409, "answers_connectors", "Connectors answer as this agent (routing.defaultAgentId), so it can't be removed. Make another agent the default first.");
  if (deps.running(id)) refuse(409, "running", RUNNING_TEXT);
  const twin = agentIdCaseTwin(current, id);
  if (twin !== undefined) refuse(409, "case_twin", caseTwinText(id, twin));

  const next = clone(current);
  // Whether Users could use the agent just before the lists are cleared (#675): a User who reopens its chat is told it
  // was removed only then; for anyone else it stays an agent they never had.
  const usersCouldAsk = mayAddressAgent(current, id, "non_owner");
  removeAgentEverywhere(next, id);
  validate(next, current);
  const list = (path: string) => path === "routing.nonOwnerAgents" || path === "routing.delegation.agents" || /^agents\.[^.]+\.delegation\.mayAsk$/.test(path);
  checkAdvanced(advancedPaths(current, next, (path) => path === `agents.${id}` || path.startsWith(`agents.${id}.`) || list(path), false), deps);
  deps.writeConfig(next);

  let moved: ReturnType<typeof moveRemovedFiles>;
  try {
    moved = moveRemovedFiles(context.configPath, id, next, deps.formationMarkerPath(id));
  } catch {
    moved = { identity: "left", note: `agents/${id}/ was left in place: it couldn't be moved.` };
  }
  const removedAt = new Date().toISOString();
  const recordNote = writeRemovedAgents(context.paths.dataDir, [...readRemovedAgents(context.paths.dataDir).filter((entry) => entry.id !== id), { id, name: view.name, removedAt, usersCouldAsk }]);
  // Its sandbox, token, credential and egress entries go before the answer (#396, CL5).
  await deps.sandboxAfterRemoval?.();
  const note = [moved.note, recordNote].filter(Boolean).join(" ");
  return {
    status: 200,
    body: { ok: true, removed: id, kept: { conversations: true, memory: true, identity: moved.identity }, ...(note ? { note } : {}) },
    audit: { action: "agent_removed", agentId: id, identity: moved.identity },
  };
}

/** `POST /admin/agents`, `PATCH /admin/agents/<id>` and `DELETE /admin/agents/<id>` (the dispatcher in agents-api.ts picks them). */
export async function handleAdminAgentsWrite(req: IncomingMessage, res: ServerResponse, url: URL, context: AdminAgentsContext, deps: AdminAgentsWriteDeps): Promise<void> {
  const method = req.method ?? "";
  const target = method === "POST" ? undefined : url.pathname.slice("/admin/agents/".length);
  // The body first (DELETE takes none), then everything else under the lock, so a slow body can't write back a stale copy.
  const body = method === "DELETE" ? {} : await deps.readBody(req, res);
  if (!body) {
    // The admin API's reader has answered 400 (not a JSON object, or too large): audited as a refusal too.
    deps.audit({ action: "refused", status: 400, method, reason: "invalid_body", ...(target ? { agentId: target.slice(0, 64) } : {}) });
    return;
  }
  await deps.writeLock(async () => {
    try {
      if (method === "POST") {
        const result = await create(body, context, deps);
        deps.audit(result.audit);
        deps.sendJson(res, result.status, result.body);
      } else if (method === "PATCH") {
        const result = await change(req, body, url, context, deps);
        for (const event of result.audit) deps.audit(event);
        deps.sendJson(res, result.status, result.body);
      } else {
        const result = await remove(req, url, context, deps);
        deps.audit(result.audit);
        deps.sendJson(res, result.status, result.body);
      }
    } catch (error) {
      if (!(error instanceof Refused)) throw error;
      const { status, ...refusal } = error.refusal;
      deps.audit({ action: "refused", status, method, reason: refusal.code, ...(target ? { agentId: target.slice(0, 64) } : {}) });
      deps.sendJson(res, status, { ok: false, ...refusal });
    }
  });
}
