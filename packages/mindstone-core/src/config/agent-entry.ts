import type { MindStoneAgentConfig, MindStoneConfig } from "./types.js";

/**
 * An agent's own entries in `agents` (#534), for the per-agent persona and delegation switches: its
 * own key first, then its alias. `default` and `routing.defaultAgentId` name the same agent (a Console
 * turn runs as `default`, a connector turn as routing.defaultAgentId), so a setting under either key
 * answers for both; when both keys set it, the agent's own key wins. Own properties only, and only an
 * object counts as an entry.
 */
export function agentConfigEntries(config: MindStoneConfig | undefined, agentId: string | undefined): MindStoneAgentConfig[] {
  const agents = config?.agents;
  if (!agents || typeof agents !== "object" || !agentId) return [];
  const entry = (key: string): MindStoneAgentConfig[] => {
    if (!Object.prototype.hasOwnProperty.call(agents, key)) return [];
    const value: unknown = agents[key];
    return value && typeof value === "object" && !Array.isArray(value) ? [value as MindStoneAgentConfig] : [];
  };
  const configuredDefault = config?.routing?.defaultAgentId;
  const alias = typeof configuredDefault !== "string" || !configuredDefault || configuredDefault === "default"
    ? undefined
    : agentId === "default" ? configuredDefault
    : agentId === configuredDefault ? "default"
    : undefined;
  return [...entry(agentId), ...(alias ? entry(alias) : [])];
}

/** One of the agent's own settings (#534): from its own key, else its alias's (see agentConfigEntries). */
export function agentSetting<K extends keyof MindStoneAgentConfig>(config: MindStoneConfig | undefined, agentId: string | undefined, key: K): unknown {
  for (const entry of agentConfigEntries(config, agentId)) {
    if (Object.prototype.hasOwnProperty.call(entry, key) && entry[key] !== undefined) return entry[key];
  }
  return undefined;
}

/** A persona id that can never load (not one folder name): a malformed setting fails the turn closed. */
const UNLOADABLE_PERSONA_ID = "(not a persona id)";

/**
 * The agent's own persona id (`agents.<id>.persona`), or undefined when it has none: unset, null or ""
 * (a value of spaces only, which validation refuses, reads as none too). Any other value that isn't a string (a hand-edited config) yields an id that can't load, so
 * the turn fails closed (no skills, no knowledge bases) instead of answering with everything.
 */
export function agentPersonaId(config: MindStoneConfig | undefined, agentId: string | undefined): string | undefined {
  const value = agentSetting(config, agentId, "persona");
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "string") return UNLOADABLE_PERSONA_ID;
  return value.trim() ? value : undefined;
}

/**
 * What is wrong with the agents' delegation switches (`agents.<id>.delegation`, #534); empty when
 * nothing is. `delegation` must be an object; `askable` and `askSelf` true or false; `mayAsk` "all" or a
 * list of configured agent ids (`default` and routing.defaultAgentId always count). With `before` (the
 * config a write starts from), only a value the write sets or changes counts: one already in the
 * config (an agent removed by hand that a list still names) never blocks an unrelated save; the doctor
 * reports it, and the gateway reads it as narrowing only.
 */
export function agentDelegationIssues(config: unknown, before?: unknown): string[] {
  const issues: string[] = [];
  const isObject = (value: unknown): value is Record<string, unknown> => Boolean(value) && typeof value === "object" && !Array.isArray(value);
  const c = isObject(config) ? config : {};
  if (!isObject(c.agents)) return issues;
  const b = isObject(before) ? before : {};
  const checkAll = before === undefined;
  const agentIds = new Set<string>(["default", ...Object.keys(c.agents)]);
  const routing = isObject(c.routing) ? c.routing : {};
  if (typeof routing.defaultAgentId === "string") agentIds.add(routing.defaultAgentId);
  const beforeAgents = isObject(b.agents) ? b.agents : {};
  for (const [id, agent] of Object.entries(c.agents)) {
    if (!isObject(agent) || !Object.hasOwn(agent, "delegation")) continue;
    const value = agent.delegation;
    const was = isObject(beforeAgents[id]) ? (beforeAgents[id] as Record<string, unknown>).delegation : undefined;
    const changed = (field?: string): boolean => {
      if (checkAll) return true;
      const now = field ? (isObject(value) ? value[field] : undefined) : value;
      const then = field ? (isObject(was) ? was[field] : undefined) : was;
      return JSON.stringify(now) !== JSON.stringify(then);
    };
    if (value === null) continue;
    if (!isObject(value)) {
      if (changed()) issues.push(`agents.${id}.delegation must be an object with askable, mayAsk and askSelf`);
      continue;
    }
    for (const key of Object.keys(value)) {
      if (!["askable", "mayAsk", "askSelf"].includes(key) && changed(key)) issues.push(`agents.${id}.delegation has an unknown setting (only askable, mayAsk and askSelf)`);
    }
    for (const field of ["askable", "askSelf"] as const) {
      if (value[field] !== undefined && typeof value[field] !== "boolean" && changed(field)) issues.push(`agents.${id}.delegation.${field} must be true or false`);
    }
    const mayAsk = value.mayAsk;
    if (mayAsk !== undefined && mayAsk !== "all" && changed("mayAsk")) {
      if (!Array.isArray(mayAsk) || !mayAsk.every((entry) => typeof entry === "string")) {
        issues.push(`agents.${id}.delegation.mayAsk must be "all" or a list of agent ids`);
      } else if (mayAsk.some((entry) => !agentIds.has(entry))) {
        const unknown = (mayAsk as string[]).filter((entry) => !agentIds.has(entry));
        const named = unknown.slice(0, 5).map((entry) => JSON.stringify(entry.slice(0, 64))).join(", ");
        issues.push(`agents.${id}.delegation.mayAsk names an agent that isn't configured: ${named}${unknown.length > 5 ? ` and ${unknown.length - 5} more` : ""}`);
      }
    }
  }
  return issues;
}
