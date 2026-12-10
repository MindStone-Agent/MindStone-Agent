import { realpathSync } from "node:fs";
import { dirname, isAbsolute, relative, resolve, sep } from "node:path";

/**
 * Config settings whose value is an id the code turns into a folder name (GHSA-95v5-rhf2-g45c). Each must be one folder
 * name: not empty, no "/" or "\", no control character, and not starting with "." (so never "." or ".."). The folder it
 * names is then always one inside its parent folder. Nothing else is refused: spaces, any letter case and any length
 * stay as setup has always allowed them (the setup wizard takes the agent id as typed).
 * - `routing.defaultAgentId`: setup's IDENTITY.md and USER.md go to `agents/<id>/` when the agent sets no file of its own.
 * - each key of `agents`: the identity-formation check reads `agents/<id>/IDENTITY.md` the same way.
 * - `personas.active` and `personas.routes[].personaId`: `<personas folder>/<id>/`.
 * - `workflows.active` and `workflows.routes[].workflowId`: `<workflows folder>/<id>/workflow.json`.
 */
const NOT_ONE_FOLDER_NAME = /[\\/\u0000-\u001f\u007f]/;

/** Whether a value is one folder name (the rule above). */
export function isConfigId(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && !value.startsWith(".") && !NOT_ONE_FOLDER_NAME.test(value);
}

const ID_RULE = "must be one folder name (no \"/\" or \"\\\", no control characters, not starting with \".\")";

/** What is wrong with the config's id settings (the list above); empty when nothing is. Names the setting, never the value. */
export function configIdIssues(config: unknown): string[] {
  const issues: string[] = [];
  const c = (config ?? {}) as {
    routing?: { defaultAgentId?: unknown };
    agents?: unknown;
    personas?: { active?: unknown; routes?: unknown };
    workflows?: { active?: unknown; routes?: unknown };
  };
  const one = (label: string, value: unknown) => {
    if (value !== undefined && !isConfigId(value)) issues.push(`${label} ${ID_RULE}`);
  };
  one("routing.defaultAgentId", c.routing?.defaultAgentId);
  if (c.agents && typeof c.agents === "object" && !Array.isArray(c.agents)) {
    for (const key of Object.keys(c.agents)) if (!isConfigId(key)) issues.push(`an agent's id (a key of agents) ${ID_RULE}`);
  }
  one("personas.active", c.personas?.active);
  one("workflows.active", c.workflows?.active);
  for (const [section, field] of [["personas", "personaId"], ["workflows", "workflowId"]] as const) {
    const routes = c[section]?.routes;
    if (!Array.isArray(routes)) continue;
    routes.forEach((rule, index) => {
      if (rule && typeof rule === "object" && !Array.isArray(rule)) one(`${section}.routes[${index}].${field}`, (rule as Record<string, unknown>)[field]);
    });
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
