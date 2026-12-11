import { realpathSync } from "node:fs";
import { dirname, isAbsolute, relative, resolve, sep } from "node:path";

/**
 * Config settings whose value is an id the code turns into a folder name (GHSA-95v5-rhf2-g45c). Each must be one folder
 * name: not empty, no "/" or "\", no control character, and not starting with "." (so never "." or ".."). The folder it
 * names is then always one inside its parent folder. Nothing else is refused: spaces, any letter case and any length
 * stay as setup has always allowed them (the setup wizard takes the agent id as typed).
 * - `routing.defaultAgentId`: setup's IDENTITY.md and USER.md go to `agents/<id>/` when the agent sets no file of its own.
 * - each key of `agents`: the identity-formation check reads `agents/<id>/IDENTITY.md` the same way.
 * - `agents.<id>.persona` (#534): `<personas folder>/<id>/`. Null or "" means none and is allowed; a value of
 *   spaces only is refused (it reads as none at run time, so it is never what was meant).
 * - `personas.active` and `personas.routes[].personaId`: `<personas folder>/<id>/`.
 * - `workflows.active` and `workflows.routes[].workflowId`: `<workflows folder>/<id>/workflow.json`.
 */
const NOT_ONE_FOLDER_NAME = /[\\/\u0000-\u001f\u007f]/;

/** Whether a value is one folder name (the rule above). */
export function isConfigId(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && !value.startsWith(".") && !NOT_ONE_FOLDER_NAME.test(value);
}

const ID_RULE = "must be one folder name (no \"/\" or \"\\\", no control characters, not starting with \".\")";

type IdSettings = {
  routing?: { defaultAgentId?: unknown };
  agents?: unknown;
  personas?: { active?: unknown; routes?: unknown };
  workflows?: { active?: unknown; routes?: unknown };
};

/** The ids a route list's rules name in this field. */
function routeIds(routes: unknown, field: string): unknown[] {
  return Array.isArray(routes) ? routes.map((rule) => (rule && typeof rule === "object" && !Array.isArray(rule) ? (rule as Record<string, unknown>)[field] : undefined)) : [];
}

/**
 * What is wrong with the config's id settings (the list above); empty when nothing is. Names the setting, never the
 * value. With `before` (the config a write starts from), only an id the write sets or changes counts: one already in
 * the config stays as it is (the doctor reports it, and each place that builds a path from it refuses it), so it never
 * blocks an unrelated save, and changing it to a good one, or removing it, saves.
 */
export function configIdIssues(config: unknown, before?: unknown): string[] {
  const issues: string[] = [];
  const c = (config ?? {}) as IdSettings;
  const b = (before ?? {}) as IdSettings;
  const checkAll = before === undefined;
  const one = (label: string, value: unknown, kept: (value: unknown) => boolean) => {
    if (value !== undefined && !isConfigId(value) && (checkAll || !kept(value))) issues.push(`${label} ${ID_RULE}`);
  };
  one("routing.defaultAgentId", c.routing?.defaultAgentId, (value) => value === b.routing?.defaultAgentId);
  if (c.agents && typeof c.agents === "object" && !Array.isArray(c.agents)) {
    const had = b.agents && typeof b.agents === "object" && !Array.isArray(b.agents) ? (b.agents as object) : {};
    for (const key of Object.keys(c.agents)) if (!isConfigId(key) && (checkAll || !Object.hasOwn(had, key))) issues.push(`an agent's id (a key of agents) ${ID_RULE}`);
    // An agent's own persona (#534): one folder name, or null for none.
    for (const [key, agent] of Object.entries(c.agents as Record<string, unknown>)) {
      if (!agent || typeof agent !== "object" || Array.isArray(agent) || !Object.hasOwn(agent, "persona")) continue;
      const value = (agent as { persona?: unknown }).persona;
      if (value === null || value === "") continue;
      const before = (had as Record<string, unknown>)[key];
      const previous = before && typeof before === "object" && !Array.isArray(before) ? (before as { persona?: unknown }).persona : undefined;
      if (typeof value === "string" && !value.trim()) {
        if (checkAll || value !== previous) issues.push(`agents.${key}.persona is only spaces: use null or "" for no persona`);
        continue;
      }
      one(`agents.${key}.persona`, value, (kept) => kept === previous);
    }
  }
  one("personas.active", c.personas?.active, (value) => value === b.personas?.active);
  one("workflows.active", c.workflows?.active, (value) => value === b.workflows?.active);
  for (const [section, field] of [["personas", "personaId"], ["workflows", "workflowId"]] as const) {
    const routes = c[section]?.routes;
    if (!Array.isArray(routes)) continue;
    const was = routeIds(b[section]?.routes, field);
    routeIds(routes, field).forEach((value, index) => one(`${section}.routes[${index}].${field}`, value, (id) => was.includes(id)));
  }
  return issues;
}

/** The real path of the nearest folder on the way to `path` that exists (links followed), and what is left after it. */
function realNearest(path: string): { real: string; rest: string } {
  let at = resolve(path);
  let rest = "";
  for (;;) {
    try {
      return { real: realpathSync(at), rest };
    } catch {
      const up = dirname(at);
      if (up === at) return { real: at, rest };
      rest = rest ? `${relative(up, at)}${sep}${rest}` : relative(up, at);
      at = up;
    }
  }
}

/**
 * Whether `target` is inside the folder `root`, by name and once every link on the way is followed (a file or folder
 * that doesn't exist yet counts by the nearest folder that does). The sinks that build a path from an id use it, so a
 * value that slips past configIdIssues still can't leave its folder.
 */
export function isInsideFolder(root: string, target: string): boolean {
  const byName = relative(resolve(root), resolve(target));
  if (byName === "" || byName.startsWith("..") || isAbsolute(byName)) return false;
  const realRoot = realNearest(root);
  const realTarget = realNearest(target);
  const realRootPath = realRoot.rest ? resolve(realRoot.real, realRoot.rest) : realRoot.real;
  const realTargetPath = realTarget.rest ? resolve(realTarget.real, realTarget.rest) : realTarget.real;
  const real = relative(realRootPath, realTargetPath);
  return real !== "" && !real.startsWith("..") && !isAbsolute(real);
}
