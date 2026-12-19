/**
 * The Agents page's read routes (#534, #539): `GET /admin/agents` and `GET /admin/agents/options`.
 *
 * - Admins only: the admin gate (the admin credential and the recorded role `admin`, #394) runs before these routes.
 * - Only the agents the config defines (the keys of `agents`). A User's own agents (`ua-` ids, listed in
 *   `<dataDir>/agents/index.json`) are never listed or resolved here, an Admin's own included (design §4.4): a config
 *   key with the `ua-` prefix in any case is left out too, since with Users' agents on that id means a User's agent.
 * - The shapes follow the User routes' (`/user/agents`, #391): refusals are `{ ok: false, error, code, field? }`, and
 *   each agent's `etag` is a strong one (quoted, never `W/`).
 * - Each view says what a turn does, read with the turn's own rules: the model with `resolveAgentModelId` (the exact
 *   key, as a turn reads it, so `default` shows what runs on it even when its persona follows the alias, #545), who may
 *   address it with the gateway's `routing.nonOwnerAgents` rule, and who it talks to with `delegateAgentsForTurn`.
 * - `options` is a reserved word, never an agent (core's isReservedAgentId): `/admin/agents/options` answers GET with
 *   the options, and any other method with 405, never the options.
 */
import { readFileSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { join } from "node:path";
import {
  ADMIN_AGENT_MODEL_NOTE,
  AGENT_NAME_RULE,
  agentFolder,
  agentIdCaseTwin,
  agentPersonaId,
  agentSetting,
  discoverMindStonePersonas,
  hasUserAgentIdPrefix,
  isAgentModelAlias,
  isConfigId,
  isPendingMindStoneIdentity,
  isPlaceholderAgentName,
  isReservedAgentId,
  loadMindStonePersona,
  modelAllowed,
  modelAllowlist,
  pagesForTokens,
  personasDirFromConfig,
  readAgentDescription,
  resolveAgentModelId,
  resolvePathRelativeToConfig,
  type MindStoneConfig,
  type MindStoneRuntimePaths,
} from "@mindstone-agent/core";
import { configEtag } from "./admin-api.js";
import { canonicalAgentId, delegateAgentsForTurn } from "./delegate.js";

/** Pi's models and providers as the admin routes show them (the gateway's adminModelListing). */
export type AdminModelListing = {
  models: Array<{ id: string; provider: string; name?: string; contextWindowTokens?: number; input?: Array<"text" | "image">; allowed: boolean }>;
  providers: Array<{ id: string; name: string; configured: boolean; modelCount: number; availableModelCount: number }>;
  error?: string;
};

/** What these routes take from the gateway (index.ts), so this module never imports it. */
export type AdminAgentsDeps = {
  sendJson: (res: ServerResponse, status: number, body: unknown) => void;
  /** Pi's models and providers, for this config and Pi agent folder. */
  modelListing: (config: MindStoneConfig | undefined, agentDir: string) => Promise<AdminModelListing>;
  /** Whether a run of this agent (a turn, or a delegated child) is going on now. */
  running: (agentId: string) => boolean;
  /** The admin API's sentence for a config file that doesn't load. */
  configUnreadableText: string;
  /** Audit a refusal these routes answer themselves (a method they don't take), for the request's user. */
  refused?: (req: IncomingMessage, event: Record<string, unknown>) => void;
  /** The write routes (`POST /admin/agents`, `PATCH` and `DELETE /admin/agents/<id>`), in agents-write.ts. */
  write?: (req: IncomingMessage, res: ServerResponse, url: URL, context: AdminAgentsContext) => Promise<void>;
};

export type AdminAgentsContext = {
  config: MindStoneConfig | undefined;
  /** The config file doesn't load now (the gateway may be running on the last one that did). */
  configError: boolean;
  configPath: string;
  paths: MindStoneRuntimePaths;
};

export const ADMIN_AGENTS_ROUTE = "/admin/agents";
export const ADMIN_AGENTS_OPTIONS_ROUTE = "/admin/agents/options";

/** How a new agent's id is made (the write routes apply it): from its name, and never a reserved or used one. */
export const AGENT_ID_RULE = "Made from the name: lower-case letters, digits and hyphens, 1 to 40 characters, starting with a letter or a digit (agent-<number> when the name gives none). Never starting with \"ua-\" (kept for Users' agents), never \"options\" or \"new\", and never an id or folder another agent has, in any case. It never changes.";
const NO_MODELS_TEXT = "There is no model to choose for a new agent: no model with a configured provider is in the install's list of available models. Add a provider's key on the Models page, or widen the list.";

/** What the Console's proxy can put in `/admin/agents/<id>` (the "addressable" rule): an id outside it is shown read-only. */
const ADDRESSABLE_ID = /^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,63}$/;
/** Characters that would make a name look different from what it is (the names route strips the same). */
const HIDDEN = /[\u0000-\u001F\u007F-\u009F\u200B-\u200F\u202A-\u202E\u2060-\u2069\uFEFF]/g;
const NAME_MAX = 80;

type TalkState = { state: "on" | "off" | "config"; reason?: string };
/** Why a pair is one-way, for a program to act on: the install's list, an agent's askable, or one side's mayAsk. */
export type PairReasonCode = "install_list" | "not_askable" | "may_ask";
type PairState = { id: string; name: string; state: "on" | "off" | "one-way"; reason?: string; reasonCode?: PairReasonCode };

/** One agent as an Admin sees it on the Agents page. */
export type AgentView = {
  id: string;
  kind: "configured";
  owner: null;
  name: string;
  nameIsPlaceholder: boolean;
  purpose: string;
  /** `id: null`: no model is set for it or for the install, so Pi runs it on a model of its own choosing. */
  model: { id: string | null; provider: string | null; contextWindowTokens?: number; pages?: number; follows: "own" | "install-default"; allowed: boolean; available: boolean };
  persona: { id: string; name: string } | null;
  access: "admins" | "everyone" | "always";
  talks: TalkState;
  pairView: PairState[];
  askSelf: boolean;
  identity: "formed" | "pending" | "missing";
  isDefault: boolean;
  answersConnectors: boolean;
  addressable: boolean;
  etag: string;
  removable: { ok: boolean; reason?: "default" | "connectors" | "case_twin" | "running" };
};

// --- Which agents ---

/**
 * The agents the config defines, as the Agents page lists them: the keys of `agents`, the default agent first, then in
 * the config's order. Never a `ua-` id (in any case): those are Users' agents, which Admins never see here.
 */
export function listedAgentIds(config: MindStoneConfig | undefined): string[] {
  const agents = config?.agents;
  if (!agents || typeof agents !== "object" || Array.isArray(agents)) return [];
  const ids = Object.keys(agents).filter((id) => {
    const entry: unknown = agents[id];
    return Boolean(entry) && typeof entry === "object" && !Array.isArray(entry) && !hasUserAgentIdPrefix(id);
  });
  const isDefault = (id: string) => isDefaultAgent(config, id);
  return [...ids.filter(isDefault), ...ids.filter((id) => !isDefault(id))];
}

/** `default` and routing.defaultAgentId name the agent that answers when no other is named (one agent, #545's alias). */
function isDefaultAgent(config: MindStoneConfig | undefined, id: string): boolean {
  return id === "default" || id === config?.routing?.defaultAgentId;
}

/** The agent connectors answer as: routing.defaultAgentId, else `default` (the gateway's connector turns). */
export function connectorAgentId(config: MindStoneConfig | undefined): string {
  return config?.routing?.defaultAgentId ?? "default";
}

// --- Name and identity ---

/** IDENTITY.md's first `# ` title, as the identity loader reads it. */
function markdownTitle(markdown: string): string | undefined {
  const title = markdown.split(/\r?\n/).map((line) => line.trim()).find((line) => line.startsWith("# "));
  return title?.replace(/^#\s+/, "").trim() || undefined;
}

function readText(path: string): string | undefined {
  try {
    return readFileSync(path, "utf-8");
  } catch {
    return undefined;
  }
}

/**
 * The agent's name as the Console's names route shows it, plus any scaffold that core recognises from the file body
 * rather than its title (core's isPlaceholderAgentName). The names route reads only the title, so for such a file it
 * shows the title where this route shows the stand-in: its IDENTITY.md title, read only through its own
 * `identityPath` (as the identity loader reads it), without hidden characters and at most 80 characters. With no such
 * file, no title, or a placeholder (core's isPlaceholderAgentName: setup's titles, or a scaffold such as the installer's), the agent has no name of its own yet
 * (`nameIsPlaceholder`), and its name is the Console's stand-in: "MindStone", or "MindStone (<id>)".
 */
function nameOf(config: MindStoneConfig | undefined, configPath: string, id: string): { name: string; nameIsPlaceholder: boolean } {
  const identityPath = config?.agents?.[id]?.identityPath;
  const markdown = typeof identityPath === "string" && identityPath ? readText(resolvePathRelativeToConfig(identityPath, configPath)) : undefined;
  const title = markdown === undefined ? undefined : markdownTitle(markdown)?.replace(HIDDEN, "").trim();
  if (title && !isPlaceholderAgentName(markdown ?? "", title)) return { name: [...title].slice(0, NAME_MAX).join(""), nameIsPlaceholder: false };
  return { name: id === "default" ? "MindStone" : `MindStone (${id})`, nameIsPlaceholder: true };
}

/**
 * Where the agent's identity stands, read where identity formation reads it (its `identityPath`, else
 * `agents/<id>/IDENTITY.md` beside the config): "missing" with no file, "pending" while it is still setup's scaffold (or
 * empty), "formed" once it is the agent's own. The `agents/<id>/` folder is found by its exact name (agentFolder,
 * #674): one stored under another spelling is another agent's, so it reads as "missing".
 */
function identityOf(config: MindStoneConfig | undefined, configPath: string, id: string): AgentView["identity"] {
  const own = config?.agents?.[id]?.identityPath;
  let path: string | undefined;
  if (typeof own === "string" && own) path = resolvePathRelativeToConfig(own, configPath);
  else if (isConfigId(id)) {
    const found = agentFolder(resolvePathRelativeToConfig("agents", configPath), id);
    path = found.ok ? join(found.path, "IDENTITY.md") : undefined;
  }
  if (!path) return "missing";
  const markdown = readText(path);
  if (markdown === undefined) return "missing";
  return !markdown.trim() || isPendingMindStoneIdentity(markdown) ? "pending" : "formed";
}

// --- Who may use it ---

/**
 * Who may address the agent, by the gateway's own rule (mayAddressAgent, #137): `default` always; every agent while
 * `routing.nonOwnerAgents` is unset; then only the ids it lists (a value that isn't a list of names lists none).
 */
export function accessOf(config: MindStoneConfig | undefined, id: string): AgentView["access"] {
  if (id === "default") return "always";
  const allowed: unknown = config?.routing?.nonOwnerAgents;
  if (allowed === undefined) return "everyone";
  return Array.isArray(allowed) && allowed.every((entry) => typeof entry === "string") && allowed.includes(id) ? "everyone" : "admins";
}

// --- Talking to other agents ---

/**
 * The config with delegation's install-wide gate open (the pi-session route, extensions on, `routing.delegation.enabled`
 * not false), so each agent's own switches and the install's list read as the turn reads them. Whether the gate is open
 * is `options.delegationAvailable`.
 */
export function withDelegationOpen(config: MindStoneConfig | undefined): MindStoneConfig {
  const routing = config?.routing ?? {};
  return {
    ...(config ?? {}),
    routing: {
      ...routing,
      mode: "pi-session",
      pi: { ...(routing.pi ?? {}), noExtensions: false },
      delegation: { ...(routing.delegation ?? {}), enabled: true },
    },
  } as MindStoneConfig;
}

/** Whether agents may ask each other on this install at all, and why not. */
export function delegationAvailability(config: MindStoneConfig | undefined): { ok: boolean; reason?: string } {
  const routing = config?.routing;
  if (routing?.mode !== "pi-session") return { ok: false, reason: "Agents can ask each other only on the pi-session route (routing.mode)." };
  if (routing?.pi?.noExtensions) return { ok: false, reason: "Agents can't ask each other while routing.pi.noExtensions is set." };
  if (routing?.delegation?.enabled === false) return { ok: false, reason: "Agents asking each other is turned off on this install (routing.delegation.enabled)." };
  return { ok: true };
}

/** The raw per-agent switches, read as the turn reads them (own key, else the default agent's alias). */
function switchesOf(config: MindStoneConfig | undefined, id: string): { malformed: boolean; askable?: unknown; mayAsk?: unknown } {
  const value = agentSetting(config, id, "delegation");
  if (value === undefined || value === null) return { malformed: false };
  if (typeof value !== "object" || Array.isArray(value)) return { malformed: true };
  const record = value as Record<string, unknown>;
  return { malformed: false, askable: record.askable, mayAsk: record.mayAsk };
}

/**
 * The agent's one switch, "Talks to other agents": on unless the config turns it off. Off when nobody may ask it
 * (`askable` false) and it asks nobody (`mayAsk` empty), which is what the page writes; "config" when other agents
 * can't ask it but it may still ask them (set in the config by hand), with the setting named. An agent others may ask
 * whose `mayAsk` is empty is on with every pair off (what turning its pairs off one by one leaves).
 */
export function talksOf(config: MindStoneConfig | undefined, id: string): TalkState {
  const own = switchesOf(config, id);
  if (own.malformed) return { state: "off", reason: `agents.${id}.delegation isn't an object, so it reads as off.` };
  const askableOff = !(own.askable === undefined || own.askable === true);
  const asksNobody = own.mayAsk !== undefined && own.mayAsk !== "all" && !(Array.isArray(own.mayAsk) && own.mayAsk.every((entry) => typeof entry === "string") && own.mayAsk.length > 0);
  if (askableOff && asksNobody) return { state: "off" };
  if (askableOff) return { state: "config", reason: `Other agents can't ask it (agents.${id}.delegation.askable is false), but it can ask them.` };
  return { state: "on" };
}

/** The setting that keeps `from` from asking `to`, in the order the turn's rule applies them: a sentence and its code. */
export function blockedBy(config: MindStoneConfig | undefined, from: string, to: string): { reason: string; reasonCode: PairReasonCode } {
  const listed: unknown = config?.routing?.delegation?.agents;
  if (listed !== undefined) {
    const names = Array.isArray(listed) && listed.every((entry) => typeof entry === "string") ? (listed as string[]).map((entry) => canonicalAgentId(config, entry)) : [];
    if (!names.includes(canonicalAgentId(config, to))) return { reason: `routing.delegation.agents doesn't name ${to}, so ${from} can't ask it.`, reasonCode: "install_list" };
  }
  const theirs = switchesOf(config, to);
  if (theirs.malformed || !(theirs.askable === undefined || theirs.askable === true)) return { reason: `agents.${to}.delegation.askable is false, so ${from} can't ask ${to}.`, reasonCode: "not_askable" };
  return { reason: `agents.${from}.delegation.mayAsk doesn't name ${to}, so ${from} can't ask it.`, reasonCode: "may_ask" };
}

// --- Models ---

type ModelDetails = ReadonlyMap<string, AdminModelListing["models"][number]>;

/**
 * The model the agent's turns run on, as a turn resolves it (resolveAgentModelId): its own `defaultModel` under its
 * own key (exactly that key: the default agent's alias isn't followed for the model, as at run time, #545), then the
 * install's `routing.defaultModel`. An agent alias in their place names no model: Pi then runs a model of its own choosing.
 */
function modelOf(config: MindStoneConfig | undefined, id: string, details: ModelDetails, configuredProviders: ReadonlySet<string>, piRoute: boolean): AgentView["model"] {
  const resolved = resolveAgentModelId({ config, agentId: id });
  const modelId = isAgentModelAlias(resolved, config) ? null : resolved;
  const own = config?.agents?.[id]?.defaultModel;
  const follows = typeof own === "string" && own && !isAgentModelAlias(own, config) ? "own" : "install-default";
  const allowlist = modelAllowlist(config);
  if (modelId === null) {
    // Pi's own choice, which the install's list can't check; it runs when Pi has a model with a configured provider.
    const anyRunnable = [...details.values()].some((model) => configuredProviders.has(model.provider));
    return { id: null, provider: null, follows, allowed: allowlist.kind !== "list", available: !piRoute || anyRunnable };
  }
  const detail = details.get(modelId);
  const contextWindowTokens = detail?.contextWindowTokens;
  const pages = pagesForTokens(contextWindowTokens);
  return {
    id: modelId,
    provider: detail?.provider ?? modelId.split("/")[0]!,
    ...(contextWindowTokens ? { contextWindowTokens } : {}),
    ...(pages !== undefined ? { pages } : {}),
    follows,
    allowed: modelAllowed(allowlist, modelId),
    // Off the Pi routes there is no model list to check against (as for a User's agent).
    available: !piRoute || Boolean(detail && configuredProviders.has(detail.provider)),
  };
}

// --- Personas ---

type PersonaOption = { id: string; name: string; skills: string[] };

/** The personas that load, with their skills, from the install's personas folder. */
function personaOptions(config: MindStoneConfig | undefined, paths: MindStoneRuntimePaths): PersonaOption[] {
  const dir = personasDirFromConfig(config, paths);
  const options: PersonaOption[] = [];
  for (const summary of discoverMindStonePersonas(dir)) {
    if (summary.error) continue;
    const loaded = loadMindStonePersona(dir, summary.id);
    if (loaded.ok) options.push({ id: loaded.persona.id, name: loaded.persona.name, skills: [...loaded.persona.skills] });
  }
  return options;
}

// --- The views ---

/** Every agent's view, and what they share, read once per request. */
export async function buildAgentViews(context: AdminAgentsContext, deps: Pick<AdminAgentsDeps, "modelListing" | "running">): Promise<{ views: AgentView[]; listing: AdminModelListing; personas: PersonaOption[] }> {
  const { config, configPath, paths } = context;
  const agentDir = config?.routing?.pi?.agentDir ?? paths.piAgentDir;
  const listing = await deps.modelListing(config, agentDir);
  const details: ModelDetails = new Map(listing.models.map((model) => [model.id, model]));
  const configuredProviders = new Set(listing.providers.filter((provider) => provider.configured).map((provider) => provider.id));
  const mode = config?.routing?.mode;
  const piRoute = mode === "pi" || mode === "pi-session";
  const personas = personaOptions(config, paths);
  const personaNames = new Map(personas.map((persona) => [persona.id, persona.name]));
  const ids = listedAgentIds(config);
  const names = new Map(ids.map((id) => [id, nameOf(config, configPath, id)]));
  // Who each agent may ask, by the turn's own rule (an owner's turn), with the install-wide gate open.
  const open = withDelegationOpen(config);
  const asks = new Map(ids.map((id) => [id, new Set(delegateAgentsForTurn(open, "owner", id, () => true))]));
  const canAsk = (from: string, to: string): boolean => asks.get(from)?.has(canonicalAgentId(config, to)) === true;
  const views = ids.map((id): AgentView => {
    const { name, nameIsPlaceholder } = names.get(id)!;
    const personaId = agentPersonaId(config, id);
    const pairView = ids
      .filter((other) => canonicalAgentId(config, other) !== canonicalAgentId(config, id))
      .map((other): PairState => {
        const out = canAsk(id, other);
        const back = canAsk(other, id);
        const otherName = names.get(other)!.name;
        if (out && back) return { id: other, name: otherName, state: "on" };
        if (!out && !back) return { id: other, name: otherName, state: "off" };
        return { id: other, name: otherName, state: "one-way", ...(out ? blockedBy(config, other, id) : blockedBy(config, id, other)) };
      });
    const talks = talksOf(config, id);
    const askSelf = canAsk(id, id);
    const access = accessOf(config, id);
    const identity = identityOf(config, configPath, id);
    const isDefault = isDefaultAgent(config, id);
    const answersConnectors = id === connectorAgentId(config);
    const persona = personaId ? { id: personaId, name: personaNames.get(personaId) ?? personaId } : null;
    // `default` is never removed; the agent connectors answer as isn't either, nor one of a case-twin pair (its
    // removal is refused: agents-write.ts). A running one waits (best effort).
    const removable: AgentView["removable"] = id === "default"
      ? { ok: false, reason: "default" }
      : answersConnectors
        ? { ok: false, reason: "connectors" }
        : agentIdCaseTwin(config, id) !== undefined
          ? { ok: false, reason: "case_twin" }
          : deps.running(id)
            ? { ok: false, reason: "running" }
            : { ok: true };
    return {
      id,
      kind: "configured",
      owner: null,
      name,
      nameIsPlaceholder,
      purpose: readAgentDescription(config?.agents?.[id]?.description).description ?? "",
      model: modelOf(config, id, details, configuredProviders, piRoute),
      persona,
      access,
      talks,
      pairView,
      askSelf,
      identity,
      isDefault,
      answersConnectors,
      addressable: ADDRESSABLE_ID.test(id) && !isReservedAgentId(id),
      // The pairs by id and state only: another agent's rename changes that agent's etag, not this one's.
      etag: agentEtag(config, id, { name, nameIsPlaceholder, persona: personaId ?? null, access, talks, pairs: pairView.map((pair) => [pair.id, pair.state]), askSelf, identity }),
      removable,
    };
  });
  return { views, listing, personas };
}

/** JSON with every object's keys in order, so the same entry always gives the same text. */
function stableJson(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(stableJson).join(",")}]`;
  if (value && typeof value === "object") {
    return `{${Object.keys(value as object).sort().map((key) => `${JSON.stringify(key)}:${stableJson((value as Record<string, unknown>)[key])}`).join(",")}}`;
  }
  return JSON.stringify(value) ?? "null";
}

/**
 * One agent's etag: keyed (the config etag's per-process key) over the agent's own entry as stored, and what the page
 * shows of it that other settings decide (its name from IDENTITY.md, its persona through the alias, who may use it,
 * who it talks to, its identity). A save elsewhere in the config doesn't change it; a rename does. Strong (quoted).
 */
function agentEtag(config: MindStoneConfig | undefined, id: string, shown: Record<string, unknown>): string {
  return configEtag(stableJson(["agent", id, config?.agents?.[id] ?? null, shown]));
}

// --- The routes ---

export async function handleAdminAgentsRequest(req: IncomingMessage, res: ServerResponse, url: URL, context: AdminAgentsContext, deps: AdminAgentsDeps): Promise<void> {
  const route = url.pathname;
  const methodNotAllowed = (takes = "GET") => {
    deps.refused?.(req, { status: 405, method: req.method, path: route, reason: "method_not_allowed" });
    deps.sendJson(res, 405, { ok: false, error: `This route takes ${takes}.`, code: "method_not_allowed" });
  };
  const configUnreadable = () => deps.sendJson(res, 503, { ok: false, error: deps.configUnreadableText, code: "config_unreadable" });

  if (route === ADMIN_AGENTS_ROUTE) {
    if (req.method === "POST" && deps.write) return deps.write(req, res, url, context);
    if (req.method !== "GET") return methodNotAllowed(deps.write ? "GET or POST" : "GET");
    if (context.configError) return configUnreadable();
    const { views } = await buildAgentViews(context, deps);
    deps.sendJson(res, 200, { ok: true, agents: views });
    return;
  }

  // `options` is a route word, never an agent: only GET reads the options; any other method is refused, never answered with them.
  if (route === ADMIN_AGENTS_OPTIONS_ROUTE && req.method === "GET") {
    if (context.configError) return configUnreadable();
    const { views, listing, personas } = await buildAgentViews(context, deps);
    const config = context.config;
    const configuredProviders = new Set(listing.providers.filter((provider) => provider.configured).map((provider) => provider.id));
    // The one list the form shows: Pi's models the install's list allows, whose provider is configured (has its key).
    const models = listing.models
      .filter((model) => model.allowed && configuredProviders.has(model.provider))
      .map((model) => {
        const pages = pagesForTokens(model.contextWindowTokens);
        return {
          id: model.id,
          provider: model.provider,
          ...(model.name ? { name: model.name } : {}),
          ...(model.contextWindowTokens ? { contextWindowTokens: model.contextWindowTokens } : {}),
          ...(pages !== undefined ? { pages } : {}),
          readsImages: model.input?.includes("image") === true,
        };
      });
    const installDefault = config?.routing?.defaultModel;
    const defaultModelForNew = installDefault && models.some((model) => model.id === installDefault) ? installDefault : models[0]?.id ?? null;
    deps.sendJson(res, 200, {
      ok: true,
      models,
      defaultModelForNew,
      personas,
      agents: views.map((view) => ({ id: view.id, name: view.name })),
      // The seam for a per-Admin cap: none today.
      limits: { max: null, remaining: null },
      canCreate: models.length > 0,
      ...(models.length > 0 ? {} : { reason: NO_MODELS_TEXT, code: "no_models" }),
      nameRule: AGENT_NAME_RULE,
      idRule: AGENT_ID_RULE,
      modelNote: ADMIN_AGENT_MODEL_NOTE,
      delegationAvailable: delegationAvailability(config),
    });
    return;
  }
  if (route === ADMIN_AGENTS_OPTIONS_ROUTE) return methodNotAllowed();

  // One agent: `PATCH` and `DELETE /admin/agents/<id>` change and remove it (agents-write.ts, which answers 404 not_found
  // for an id it doesn't list, a User agent's included). Anything else here is the admin API's unknown endpoint.
  if (deps.write && /^\/admin\/agents\/[^/]+$/.test(route) && (req.method === "PATCH" || req.method === "DELETE")) return deps.write(req, res, url, context);
  deps.sendJson(res, 404, { ok: false, error: "unknown admin endpoint" });
}
