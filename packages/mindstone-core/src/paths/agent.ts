import { existsSync, lstatSync, readFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import type { MindStoneConfig } from "../config/types.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "./runtime.js";
import { isInsideFolder } from "../security/config-ids.js";
import { agentFolder } from "./agent-folder.js";

/**
 * Where an agent's own data lives (#391, MULTI_USER_AGENTS_DESIGN.md §4.3).
 *
 * - The default store: the install's data as it is today. "default" and every other agent id that isn't a listed User
 *   agent resolve here, `config.agents` included (§13 step 2), with every path exactly as runtimePathsFromEnv and the
 *   config overrides (memory.files, knowledgebases.dir) give it. No file moves.
 * - A User agent's store: an id matching USER_AGENT_ID, listed in `<dataDir>/agents/index.json`, with
 *   `multiUser.enabled` on. Everything it keeps is under one root, `<dataDir>/agents/<id>/`. The env and config path
 *   overrides apply to the default store only.
 * - Anything else that claims to be a User agent (an id starting "ua-") is refused with an AgentPathsError, never sent
 *   to the default store. The one exception: while `multiUser.enabled` is off, a `config.agents` key that already
 *   starts "ua-" is a configured agent as before (the doctor warns; a new one can't be saved).
 *
 * An AgentPaths object keeps the install's fields (`root`, `runtimeDir`, `dataDir`, `tokenDir`, `piAgentDir`), so one
 * handed to an install helper (the config, approvals, the admin audit) still reaches the install's files. The
 * per-agent fields (`memoryDir`, `journalDir`, `logPath`, `memoryIndexPath`, `vectorDir`, `transcriptDir`,
 * `piSessionDir`) are the agent's, and every other per-agent file is under agentDataDir().
 */
export type AgentPaths = MindStoneRuntimePaths & {
  /** The id asked for, or "default" for the default store when none was given. */
  agentId: string;
  /** "user": a User agent's store under `<dataDir>/agents/<id>/`. "default": the install's data. */
  store: "default" | "user";
  /** The folder the agent's own files are under: the install's data folder for the default store. */
  agentRoot: string;
  /** The install's own paths, as runtimePathsFromEnv gave them (the default store's per-agent fields included). */
  install: MindStoneRuntimePaths;
};

/** The default store's id. */
export const DEFAULT_AGENT_ID = "default";
/** A User agent's id (§4.2): opaque, prefixed so it can't be a `config.agents` key. */
export const USER_AGENT_ID = /^ua-[a-z0-9]+$/;
/** The prefix every User agent id starts with; a `config.agents` key may not take it (configReservedAgentIdIssues). */
export const USER_AGENT_ID_PREFIX = "ua-";

/** Why an id has no store (or no store this caller may use), for a caller to turn into a refusal; never a crash. */
export type AgentPathsErrorCode = "invalid_agent_id" | "unknown_agent" | "multi_user_off" | "not_allowed" | "store_outside";

/** A typed refusal: an id that claims to be a User agent but has no store. The message names no path. */
export class AgentPathsError extends Error {
  readonly code: AgentPathsErrorCode;
  readonly agentId: string;
  constructor(code: AgentPathsErrorCode, agentId: string) {
    super(
      code === "invalid_agent_id"
        ? "that agent id isn't a User agent id (ua- followed by lower-case letters and digits)"
        : code === "unknown_agent"
          ? "there is no User agent with that id"
          : code === "multi_user_off"
            ? "User agents are off on this install (multiUser.enabled)"
            : code === "store_outside"
              ? "that agent's folder isn't inside the agents folder"
              : "that agent isn't available to this caller",
    );
    this.name = "AgentPathsError";
    this.code = code;
    this.agentId = agentId;
  }
}

/** Whether multi-user agents are on: `multiUser.enabled` true in the config, set on the gateway host. Off by default. */
export function multiUserEnabled(config: MindStoneConfig | undefined): boolean {
  return config?.multiUser?.enabled === true;
}

/** The default store: today's paths, exactly. */
export function defaultAgentPaths(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): AgentPaths {
  if (isAgentPaths(paths) && paths.store === "default") return paths;
  const base = installPathsOf(paths);
  return { ...base, agentId: DEFAULT_AGENT_ID, store: "default", agentRoot: base.dataDir, install: base };
}

/** A paths object as an AgentPaths: an AgentPaths as it is, plain runtime paths as the default store. */
export function agentPathsOf(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): AgentPaths {
  return isAgentPaths(paths) ? paths : defaultAgentPaths(paths);
}

export function isAgentPaths(paths: MindStoneRuntimePaths): paths is AgentPaths {
  const candidate = paths as Partial<AgentPaths>;
  return (candidate.store === "default" || candidate.store === "user") && typeof candidate.agentRoot === "string" && typeof candidate.agentId === "string" && typeof candidate.install === "object" && candidate.install !== null;
}

/** Whether these paths are a User agent's store, where the install's path overrides (memory.files, knowledgebases.dir) don't apply. */
export function isUserAgentStore(paths: MindStoneRuntimePaths | undefined): boolean {
  return paths !== undefined && isAgentPaths(paths) && paths.store === "user";
}

/** One key per store: "default" for the default store (whichever configured agent), the agent's id for a User agent. */
export function agentStoreKey(paths: MindStoneRuntimePaths): string {
  const agent = agentPathsOf(paths);
  return agent.store === "user" ? agent.agentId : DEFAULT_AGENT_ID;
}

/**
 * The folder an agent's per-agent files go under (working notes, todos, files, weights, logs, the Console's
 * conversation paths, the classification sidecar): the install's data folder for the default store, so every one of
 * those paths is today's, and `<dataDir>/agents/<id>/` for a User agent.
 */
export function agentDataDir(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return agentPathsOf(paths).agentRoot;
}

/**
 * The paths for an agent's store (the rules at the top of this file). Throws AgentPathsError for an id starting "ua-"
 * that has no store; tryPathsForAgent returns it instead.
 */
export function pathsForAgent(agentId: string | undefined, options: { config?: MindStoneConfig; paths?: MindStoneRuntimePaths } = {}): AgentPaths {
  const resolved = tryPathsForAgent(agentId, options);
  if (!resolved.ok) throw resolved.error;
  return resolved.paths;
}

/** pathsForAgent, with a refusal as a value: `{ ok: false, error }` for an id starting "ua-" that has no store. */
export function tryPathsForAgent(
  agentId: string | undefined,
  options: { config?: MindStoneConfig; paths?: MindStoneRuntimePaths } = {},
): { ok: true; paths: AgentPaths } | { ok: false; error: AgentPathsError } {
  const base = installPathsOf(options.paths ?? runtimePathsFromEnv());
  const id = agentId ?? DEFAULT_AGENT_ID;
  const on = multiUserEnabled(options.config);
  // An id that spells the prefix another way than exactly "ua-" (another case, full-width forms, spaces, zero-width or
  // control characters, a "mindstone/" in front, folded as spellsUserAgentId): with User agents on it is refused (on a
  // case-insensitive disk "UA-abc1" is a User agent's folder). Off (#555), it is refused too, unless the config defines
  // an agent of that exact id: it names a User agent, and never runs as the default agent.
  const spelled = spellsUserAgentId(id) && !id.startsWith(USER_AGENT_ID_PREFIX);
  if (on && spelled) return { ok: false, error: new AgentPathsError("invalid_agent_id", id) };
  if (!on && spelled && !isConfiguredAgentId(options.config, id)) return { ok: false, error: new AgentPathsError("multi_user_off", id) };
  if (!id.startsWith(USER_AGENT_ID_PREFIX)) return { ok: true, paths: { ...defaultAgentPaths(base), agentId: id } };
  // A `config.agents` key that already starts "ua-" keeps working while User agents are off (F3: the doctor warns).
  // With them on, the prefix means a User agent only.
  if (!on && isConfiguredAgentId(options.config, id)) return { ok: true, paths: { ...defaultAgentPaths(base), agentId: id } };
  if (!USER_AGENT_ID.test(id)) return { ok: false, error: new AgentPathsError("invalid_agent_id", id) };
  if (!on) return { ok: false, error: new AgentPathsError("multi_user_off", id) };
  if (!readUserAgentIndex(base.dataDir).agents.some((agent) => agent.id === id)) return { ok: false, error: new AgentPathsError("unknown_agent", id) };
  const paths = userAgentPaths(base, id);
  // One confinement root, checked as the store is resolved (storeStaysInPlace): the folder and each top-level store
  // entry in it that exists are themselves, not links. A deeper or later link needs write access to the host's data folder.
  if (!storeStaysInPlace(join(base.dataDir, "agents"), paths.agentRoot, id)) return { ok: false, error: new AgentPathsError("store_outside", id) };
  return { ok: true, paths };
}

/**
 * Whether an id spells the User agent prefix: folded the way the gateway folds a model id (NFKC, so full-width forms
 * read as ASCII; whitespace, control and format characters such as zero-width spaces removed; lower case), it starts
 * "ua-", with or without "mindstone/" (any number of slashes) in front.
 */
export function spellsUserAgentId(id: string): boolean {
  const folded = id.normalize("NFKC").replace(/[\s\p{Cc}\p{Cf}]/gu, "").toLowerCase();
  return /^(mindstone\/+)?ua-/.test(folded);
}

function isConfiguredAgentId(config: MindStoneConfig | undefined, id: string): boolean {
  const agents = config?.agents;
  return Boolean(agents && typeof agents === "object" && !Array.isArray(agents) && Object.hasOwn(agents, id));
}

/** The entries under a User agent's folder the gateway reads and writes (#391): each must be a real folder or file there. */
const USER_AGENT_STORE_ENTRIES = [
  "memory", "memory/learned", "journals", "LOG.md", "vectors", "transcripts", "pi-sessions", "memory-weights", "logs", "working-notes",
  "todos", "files", "console", "console/paths", "classification", "knowledgebases", "knowledgebases/documents", "agent-saves",
  "IDENTITY.md", "USER.md",
];

/**
 * Whether a User agent's folder is where its id says, once links are followed: inside `agentsDir` (a folder not made
 * yet counts by the nearest one that is); found in the agents folder by its exact name (agentFolder), so an entry whose
 * name differs only in case, or that this disk treats as the same name (on macOS "ua-ß1" for "ua-ss1"), refuses it,
 * whatever realpath returns there; and, when it exists, exactly
 * `<agentsDir>/<id>` once links are followed (realpathSync.native), so a link to another agent's folder is refused.
 * Each top-level store entry (USER_AGENT_STORE_ENTRIES) that exists must be that entry itself, not a link; anything
 * below them isn't checked. Checked when the store is resolved: a link someone with write access to the host's data
 * folder plants below the top level, or afterwards, isn't caught (the host's data folder is the trust boundary). The
 * files the gateway reads by name in a User agent's folder (IDENTITY.md and USER.md) are opened without following links.
 */
function storeStaysInPlace(agentsDir: string, agentRoot: string, id: string): boolean {
  if (!isInsideFolder(agentsDir, agentRoot)) return false;
  const found = agentFolder(agentsDir, id);
  // "missing": nothing of that name yet, in any case or spelling this disk treats as the same (not even a link).
  // Another such entry in its place, or an agents folder that can't be listed, is refused.
  if (!found.ok) return found.reason === "missing";
  let root: string;
  try {
    root = realpathSync.native(agentRoot);
    if (root !== join(realpathSync.native(agentsDir), id)) return false;
  } catch {
    return false; // A link that leads nowhere.
  }
  for (const entry of USER_AGENT_STORE_ENTRIES) {
    const at = join(agentRoot, entry);
    let link: boolean;
    try {
      link = lstatSync(at).isSymbolicLink();
    } catch {
      continue; // Not made yet.
    }
    if (link) return false;
    try {
      if (realpathSync.native(at) !== join(root, entry)) return false;
    } catch {
      return false;
    }
  }
  return true;
}

/** A listed User agent's paths: everything under `<dataDir>/agents/<id>/`. The id must already be checked. */
function userAgentPaths(base: MindStoneRuntimePaths, id: string): AgentPaths {
  const agentRoot = join(base.dataDir, "agents", id);
  return {
    ...base,
    vectorDir: join(agentRoot, "vectors"),
    transcriptDir: join(agentRoot, "transcripts"),
    piSessionDir: join(agentRoot, "pi-sessions"),
    memoryDir: join(agentRoot, "memory"),
    journalDir: join(agentRoot, "journals"),
    logPath: join(agentRoot, "LOG.md"),
    memoryIndexPath: join(agentRoot, "memory", "MEMORY.md"),
    agentId: id,
    store: "user",
    agentRoot,
    install: base,
  };
}

/** Plain runtime paths: the install's own, without the agent fields an AgentPaths carries. */
export function installPathsOf(paths: MindStoneRuntimePaths): MindStoneRuntimePaths {
  const source = isAgentPaths(paths) ? paths.install : paths;
  const { root, runtimeDir, piAgentDir, piSessionDir, dataDir, tokenDir, vectorDir, transcriptDir, memoryDir, journalDir, logPath, memoryIndexPath } = source;
  return { root, runtimeDir, piAgentDir, piSessionDir, dataDir, tokenDir, vectorDir, transcriptDir, memoryDir, journalDir, logPath, memoryIndexPath };
}

// --- The agent index (§4.2): `<dataDir>/agents/index.json`. Read and checked here (versions 1 and 2); the routes that
// create agents write version 2.

/** One User agent: its owner, its name, and the model chosen when it was created. */
export type UserAgentRecord = {
  id: string;
  /** The owner's key: `console:<user part>` (consoleUserOwnerKey of the forwarded user id). */
  ownerKey: string;
  name: string;
  createdAt: string;
  /** What the agent is for (version 2; empty when not given). */
  description: string;
  /** The model chosen when the agent was created, locked to it (version 2). A version 1 entry has none (null). */
  model: string | null;
  /** Ranked Recall: on unless deliberately turned off (version 2; a version 1 entry is on). */
  rankedRecall: boolean;
  updatedAt?: string;
};
export type UserAgentIndex = {
  /** Whether the file exists. */
  exists: boolean;
  /** The entries that pass every check. */
  agents: UserAgentRecord[];
  /** Each entry or file problem, by place and reason; never a value. */
  problems: Array<{ place: string; reason: string }>;
  /**
   * Agents whose removal started and hasn't finished (version 2 `removed: true`): never used, listed or counted, and
   * only their owner's removal may finish them (#391 part b). Their ids stay taken until the entry goes.
   */
  removing: Array<{ id: string; ownerKey: string; name: string }>;
};

/** The version the index is written in. Version 1 (`id, ownerKey, name, createdAt`) is still read. */
export const USER_AGENT_INDEX_VERSION = 2;
const USER_AGENT_INDEX_VERSIONS_READ: readonly number[] = [1, 2];
/** A model id as an agent records it: `provider/model`, one line, at most 200 characters. */
const RECORD_MODEL_ID = /^[^/\s]+\/\S+$/;

/** Whether a model id can be kept in an agent's record (the reader's rule): `provider/model`, one line, at most 200 characters. */
export function isRecordModelId(model: unknown): model is string {
  return typeof model === "string" && model.length <= 200 && RECORD_MODEL_ID.test(model);
}

export function userAgentIndexPath(dataDir: string): string {
  return join(dataDir, "agents", "index.json");
}

/**
 * The User agents listed in `<dataDir>/agents/index.json`: version 2 (`{ version: 2, agents: [{ id, ownerKey, name,
 * description, model, rankedRecall, enabledPersonas, skills, sandbox, createdAt, updatedAt }] }`), or version 1 (`{ id,
 * ownerKey, name, createdAt }`, read with no model and Ranked Recall on). An entry with a bad id, a repeated id or a
 * missing or malformed field is left out and named in `problems`; a file that isn't readable or isn't a version this
 * build reads lists no agents.
 */
export function readUserAgentIndex(dataDir: string): UserAgentIndex {
  const path = userAgentIndexPath(dataDir);
  if (!existsSync(path)) return { exists: false, agents: [], problems: [], removing: [] };
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf-8"));
  } catch {
    return { exists: true, agents: [], problems: [{ place: "the file", reason: "it isn't readable JSON" }], removing: [] };
  }
  return { exists: true, ...userAgentIndexEntries(parsed) };
}

/**
 * The checked entries of a parsed agent index (readUserAgentIndex's rules), for the reader and for the writer, which
 * reads the file itself without following a link. In version 2, `model: null` is an agent carried forward from version
 * 1 by the writer: it follows the install's routing.defaultModel, as a version 1 entry does.
 */
export function userAgentIndexEntries(parsed: unknown): Pick<UserAgentIndex, "agents" | "problems" | "removing"> {
  const file = parsed as { version?: unknown; agents?: unknown } | null;
  if (!file || typeof file !== "object" || Array.isArray(file) || !USER_AGENT_INDEX_VERSIONS_READ.includes(file.version as number) || !Array.isArray(file.agents)) {
    return { agents: [], problems: [{ place: "the file", reason: `it isn't a version 1 or ${USER_AGENT_INDEX_VERSION} agent index ({ version: ${USER_AGENT_INDEX_VERSION}, agents: [...] })` }], removing: [] };
  }
  const v2 = file.version === 2;
  const agents: UserAgentRecord[] = [];
  const problems: UserAgentIndex["problems"] = [];
  const removing: UserAgentIndex["removing"] = [];
  const seen = new Set<string>();
  file.agents.forEach((raw, index) => {
    const place = `entry ${index + 1}`;
    const entry = raw as Record<string, unknown> | null;
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) return problems.push({ place, reason: "it isn't an object" });
    if (typeof entry.id !== "string" || !USER_AGENT_ID.test(entry.id)) return problems.push({ place, reason: "its id isn't ua- followed by lower-case letters and digits" });
    if (seen.has(entry.id)) return problems.push({ place, reason: "its id is listed more than once" });
    for (const field of ["ownerKey", "name", "createdAt"] as const) {
      if (typeof entry[field] !== "string" || !(entry[field] as string).trim()) return problems.push({ place, reason: `it has no ${field}` });
    }
    // A removal that started: the agent is gone for everyone; its owner's removal finishes it.
    if (v2 && entry.removed === true) {
      seen.add(entry.id);
      removing.push({ id: entry.id, ownerKey: entry.ownerKey as string, name: entry.name as string });
      return undefined;
    }
    if (v2) {
      // null: carried forward from version 1 (the install's default model); anything else must be a model id.
      if (entry.model !== null && !isRecordModelId(entry.model)) return problems.push({ place, reason: "its model isn't a model id written as provider/model (or null, for an agent carried forward from version 1)" });
      if (typeof entry.rankedRecall !== "boolean") return problems.push({ place, reason: "its rankedRecall isn't true or false" });
      if (entry.description !== undefined && typeof entry.description !== "string") return problems.push({ place, reason: "its description isn't text" });
    }
    seen.add(entry.id);
    agents.push({
      id: entry.id,
      ownerKey: entry.ownerKey as string,
      name: entry.name as string,
      createdAt: entry.createdAt as string,
      description: v2 && typeof entry.description === "string" ? entry.description : "",
      model: v2 ? (entry.model as string | null) : null,
      rankedRecall: v2 ? (entry.rankedRecall as boolean) : true,
      ...(typeof entry.updatedAt === "string" ? { updatedAt: entry.updatedAt } : {}),
    });
    return undefined;
  });
  return { agents, problems, removing };
}

/** One listed User agent's record, or undefined. */
export function userAgentRecord(dataDir: string, id: string): UserAgentRecord | undefined {
  return readUserAgentIndex(dataDir).agents.find((agent) => agent.id === id);
}

// --- The migration marker (§13): `<dataDir>/admin/multi-user-migration.json`. Read only in MSA-1; the migration PR
// writes it when it performs the steps.

export const MULTI_USER_MIGRATION_VERSION = 1;

/** The marker, version 1: `{ version: 1, steps: { <step name>: <ISO time it ran> } }`. */
export type MultiUserMigrationMarker = { version: number; steps: Record<string, string> };

export function multiUserMigrationMarkerPath(dataDir: string): string {
  return join(dataDir, "admin", "multi-user-migration.json");
}

/** The marker's state: absent, read (version 1, its steps), or bad (unreadable, or a version this build doesn't know). */
export function readMultiUserMigrationMarker(dataDir: string): { state: "absent" } | { state: "ok"; marker: MultiUserMigrationMarker } | { state: "bad"; reason: string } {
  const path = multiUserMigrationMarkerPath(dataDir);
  if (!existsSync(path)) return { state: "absent" };
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf-8"));
  } catch {
    return { state: "bad", reason: "it isn't readable JSON" };
  }
  const marker = parsed as { version?: unknown; steps?: unknown } | null;
  if (!marker || typeof marker !== "object" || Array.isArray(marker)) return { state: "bad", reason: "it isn't an object" };
  if (marker.version !== MULTI_USER_MIGRATION_VERSION) return { state: "bad", reason: `its version isn't ${MULTI_USER_MIGRATION_VERSION}` };
  const steps = marker.steps;
  if (!steps || typeof steps !== "object" || Array.isArray(steps) || Object.values(steps).some((value) => typeof value !== "string")) {
    return { state: "bad", reason: "its steps aren't a list of step names and times" };
  }
  return { state: "ok", marker: { version: MULTI_USER_MIGRATION_VERSION, steps: { ...(steps as Record<string, string>) } } };
}

// --- Reserved agent ids (F3): a new `config.agents` key may not start with "ua-", nor be a word the agents API's
// routes use ("options", #534).

const RESERVED_AGENT_ID_RULE = `can't start with "${USER_AGENT_ID_PREFIX}" (in any case), which is kept for Users' agents`;

/**
 * Whether an id starts with the User agent prefix in any case: a configured agent's identity folder is
 * `<dataDir>/agents/<key>/`, and on a case-insensitive disk "UA-abc1" is the folder of User agent "ua-abc1".
 */
function hasReservedPrefix(id: string): boolean {
  return id.toLowerCase().startsWith(USER_AGENT_ID_PREFIX);
}

/**
 * Agent ids the Agents page (#534) uses as words in its routes, so no agent can take one: `/admin/agents/options` is the
 * options route, and an agent named "options" could never be read, changed or removed there; `new` names the
 * Console's New agent page beside the agents' own pages, so an agent named "new" could never be opened there. Compared in any case.
 */
export const RESERVED_AGENT_ROUTE_IDS: readonly string[] = ["options", "new"];
const RESERVED_ROUTE_ID_RULE = `can't be ${RESERVED_AGENT_ROUTE_IDS.map((id) => `"${id}"`).join(" or ")} (in any case), which the Agents page uses as a route`;

function isReservedRouteId(id: string): boolean {
  return RESERVED_AGENT_ROUTE_IDS.includes(id.toLowerCase());
}

/** Whether an id is kept away from configured agents: the User agent prefix or a route word, in any case. */
export function isReservedAgentId(id: string): boolean {
  return hasReservedPrefix(id) || isReservedRouteId(id);
}

/** Whether an id starts with the prefix kept for Users' agents, in any case (`ua-`, `UA-`, ...). */
export function hasUserAgentIdPrefix(id: string): boolean {
  return hasReservedPrefix(id);
}

/**
 * A `config.agents` key starting "ua-": with `before` (the config a write starts from), only a key the write adds
 * counts, so one already in the config never blocks a save (the doctor warns about it instead). Names no value.
 */
export function configReservedAgentIdIssues(config: unknown, before?: unknown): string[] {
  const issues: string[] = [];
  const checkAll = before === undefined;
  const agents = (config as { agents?: unknown } | undefined)?.agents;
  if (agents && typeof agents === "object" && !Array.isArray(agents)) {
    const had = (before as { agents?: unknown } | undefined)?.agents;
    const hadKeys = had && typeof had === "object" && !Array.isArray(had) ? (had as object) : {};
    if (Object.keys(agents).some((key) => hasReservedPrefix(key) && (checkAll || !Object.hasOwn(hadKeys, key)))) {
      issues.push(`an agent's id (a key of agents) ${RESERVED_AGENT_ID_RULE}`);
    }
    // A word the Agents page uses as a route (#534), the same way: only a key the write adds counts.
    if (Object.keys(agents).some((key) => isReservedRouteId(key) && (checkAll || !Object.hasOwn(hadKeys, key)))) {
      issues.push(`an agent's id (a key of agents) ${RESERVED_ROUTE_ID_RULE}`);
    }
  }
  // The default agent's id too: connectors and the Console fall back to it, and its identity folder is
  // `<dataDir>/agents/<id>/`, where a User agent's store would be. One already in the config never blocks a save.
  const defaultId = (config as { routing?: { defaultAgentId?: unknown } } | undefined)?.routing?.defaultAgentId;
  const hadDefault = (before as { routing?: { defaultAgentId?: unknown } } | undefined)?.routing?.defaultAgentId;
  if (typeof defaultId === "string" && hasReservedPrefix(defaultId) && (checkAll || defaultId !== hadDefault)) {
    issues.push(`routing.defaultAgentId ${RESERVED_AGENT_ID_RULE}`);
  }
  if (typeof defaultId === "string" && isReservedRouteId(defaultId) && (checkAll || defaultId !== hadDefault)) {
    issues.push(`routing.defaultAgentId ${RESERVED_ROUTE_ID_RULE}`);
  }
  return issues;
}

/**
 * Whether an id is lowercase ASCII (#674): every character is printable ASCII and none is a capital letter. A disk that
 * ignores letter case folds more than ASCII case (APFS treats "ſ" as "s", "ß" as "ss" and "ﬁ" as "fi"), and no
 * rule here can know every disk's folding, so a new id is held to the one set every disk stores as written.
 */
export function isLowercaseAsciiAgentId(id: string): boolean {
  return /^[\x20-\x7e]+$/.test(id) && !/[A-Z]/.test(id);
}

const LOWERCASE_ASCII_RULE = "must be lowercase ASCII for a new id (no capital letters and no characters outside ASCII), so no disk can fold it into another agent's folder";

/**
 * A new agent id that isn't lowercase ASCII (isLowercaseAsciiAgentId): a key the write adds to `agents`, or a
 * `routing.defaultAgentId` the write sets to an id that isn't already an `agents` key. New keys only: an id already in
 * the config still loads and saves, and choosing an existing agent as the default never counts. Names no value.
 */
export function configAgentIdAsciiIssues(config: unknown, before?: unknown): string[] {
  const issues: string[] = [];
  const checkAll = before === undefined;
  const had = (before as { agents?: unknown } | undefined)?.agents;
  const hadKeys = had && typeof had === "object" && !Array.isArray(had) ? (had as object) : {};
  const agents = (config as { agents?: unknown } | undefined)?.agents;
  if (agents && typeof agents === "object" && !Array.isArray(agents)) {
    if (Object.keys(agents).some((key) => !isLowercaseAsciiAgentId(key) && (checkAll || !Object.hasOwn(hadKeys, key)))) {
      issues.push(`an agent's id (a key of agents) ${LOWERCASE_ASCII_RULE}`);
    }
  }
  const defaultId = (config as { routing?: { defaultAgentId?: unknown } } | undefined)?.routing?.defaultAgentId;
  const hadDefault = (before as { routing?: { defaultAgentId?: unknown } } | undefined)?.routing?.defaultAgentId;
  if (typeof defaultId === "string" && !isLowercaseAsciiAgentId(defaultId) && (checkAll || (defaultId !== hadDefault && !Object.hasOwn(hadKeys, defaultId)))) {
    issues.push(`routing.defaultAgentId ${LOWERCASE_ASCII_RULE}`);
  }
  return issues;
}

/**
 * The agent ids a config names that differ only in letter case (#674): each `agents` key, `default` (always an
 * agent's id) and `routing.defaultAgentId`, as pairs of the two spellings. On a disk that ignores letter case the two
 * share one folder (`agents/Default/` is `agents/default/`), so neither can be given files of its own.
 */
export function agentIdCaseTwins(config: unknown): Array<[string, string]> {
  const c = (config ?? {}) as { agents?: unknown; routing?: { defaultAgentId?: unknown } };
  const ids = new Set<string>(["default"]);
  if (c.agents && typeof c.agents === "object" && !Array.isArray(c.agents)) for (const key of Object.keys(c.agents)) ids.add(key);
  if (typeof c.routing?.defaultAgentId === "string") ids.add(c.routing.defaultAgentId);
  const list = [...ids];
  const pairs: Array<[string, string]> = [];
  for (let i = 0; i < list.length; i += 1) {
    for (let j = i + 1; j < list.length; j += 1) if (list[i]!.toLowerCase() === list[j]!.toLowerCase()) pairs.push([list[i]!, list[j]!]);
  }
  return pairs;
}

/** The id an agent's id differs from only in letter case (agentIdCaseTwins), or undefined. */
export function agentIdCaseTwin(config: unknown, id: string): string | undefined {
  for (const [a, b] of agentIdCaseTwins(config)) {
    if (a === id) return b;
    if (b === id) return a;
  }
  return undefined;
}

/**
 * An agent id a write adds that differs only in letter case from another (#674): a new `agents` key, or a new
 * `routing.defaultAgentId`, that is a case twin (agentIdCaseTwins) of an `agents` key, `default` or the default agent.
 * Only an id the write adds or changes counts, so a config that already has a twin still loads and saves (the doctor
 * names the pair). Names the two ids.
 */
export function configAgentIdCaseTwinIssues(config: unknown, before?: unknown): string[] {
  const checkAll = before === undefined;
  const had = (before as { agents?: unknown } | undefined)?.agents;
  const hadKeys = had && typeof had === "object" && !Array.isArray(had) ? (had as object) : {};
  const hadDefault = (before as { routing?: { defaultAgentId?: unknown } } | undefined)?.routing?.defaultAgentId;
  const added = (id: string) => checkAll || (!Object.hasOwn(hadKeys, id) && id !== hadDefault && id !== "default");
  const issues: string[] = [];
  for (const [a, b] of agentIdCaseTwins(config)) {
    if (added(a) || added(b)) issues.push(`the agent ids "${a.slice(0, 64)}" and "${b.slice(0, 64)}" differ only in letter case, so on a disk that ignores case they share one folder; choose another id`);
  }
  return issues;
}

/** How many agent ids in the config start with "ua-": `config.agents` keys and `routing.defaultAgentId` (the doctor's warning). */
export function reservedConfigAgentIdCount(config: MindStoneConfig | undefined): number {
  const agents = config?.agents;
  const keys = agents && typeof agents === "object" ? Object.keys(agents).filter(hasReservedPrefix) : [];
  const defaultId = config?.routing?.defaultAgentId;
  return keys.length + (typeof defaultId === "string" && hasReservedPrefix(defaultId) && !keys.includes(defaultId) ? 1 : 0);
}
