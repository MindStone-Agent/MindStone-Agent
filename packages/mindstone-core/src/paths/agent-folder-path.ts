import { isAbsolute, relative, sep } from "node:path";
import { resolvePathRelativeToConfig } from "../config/load.js";
import { agentFolder, type AgentFolderLookup } from "./agent-folder.js";

/**
 * A file path's agent folder (#674): for a path inside `agentsDir` by name (no link followed), the folder directly in
 * `agentsDir` that it is in, looked up by its exact name (agentFolder, agent-folder.ts). Undefined for a path that isn't
 * inside `agentsDir` by name, or a file directly in it. agentFolder takes an id; a configured agent's `identityPath`
 * or `userPath` is a path, so this finds the one name in it that agentFolder is asked about.
 */
export function agentFolderOfPath(agentsDir: string, path: string): AgentFolderLookup | undefined {
  const rel = relative(agentsDir, path);
  if (!rel || rel === ".." || rel.startsWith(`..${sep}`) || isAbsolute(rel)) return undefined;
  const segments = rel.split(sep);
  if (segments.length < 2) return undefined;
  return agentFolder(agentsDir, segments[0]!);
}

/**
 * An `identityPath` or `userPath` a write sets that names a folder in `<config folder>/agents/` stored under another
 * spelling (agentFolder's "case_twin": another letter case, normalization form, or a name the disk folds), or one that
 * can't be listed: that path would open another folder's files. Only a value the write sets or changes counts.
 */
export function configAgentFolderSpellingIssues(config: unknown, before: unknown, configPath: string): string[] {
  const agentsDir = resolvePathRelativeToConfig("agents", configPath);
  const agents = (config as { agents?: unknown } | undefined)?.agents;
  if (!agents || typeof agents !== "object" || Array.isArray(agents)) return [];
  const had = (before as { agents?: Record<string, unknown> } | undefined)?.agents ?? {};
  const issues: string[] = [];
  for (const [id, entry] of Object.entries(agents as Record<string, unknown>)) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
    const was = had[id] && typeof had[id] === "object" ? (had[id] as Record<string, unknown>) : {};
    for (const key of ["identityPath", "userPath"] as const) {
      const value = (entry as Record<string, unknown>)[key];
      if (typeof value !== "string" || !value || value === was[key]) continue;
      const found = agentFolderOfPath(agentsDir, resolvePathRelativeToConfig(value, configPath));
      if (found && !found.ok && found.reason !== "missing") {
        issues.push(`agents.${id.slice(0, 64)}.${key} names a folder in agents/ that is stored under another spelling (another letter case or form) or can't be read, so it would open another folder's files; use the folder's own name`);
      }
    }
  }
  return issues;
}
