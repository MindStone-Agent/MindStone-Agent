/**
 * The kb_search tool's settings (#342 item 7): an explicit search of the knowledge bases a turn's
 * automatic recall would use. On by default; `tools.kbSearch.enabled: false` takes it away from every
 * turn. Either way is free in the Console (admin-api.ts): the tool reaches only what KB recall
 * already puts into the same turns.
 */
import type { MindStoneConfig } from "../config/types.js";

export type MindStoneKbSearchToolConfig = {
  /** On by default; false takes kb_search away from every turn. */
  enabled?: boolean;
};

/** What is wrong with the kb_search settings; empty when nothing is. */
export function kbSearchConfigIssues(tools: unknown): string[] {
  if (tools === undefined || !tools || typeof tools !== "object" || Array.isArray(tools)) return [];
  const kbSearch: unknown = (tools as { kbSearch?: unknown }).kbSearch;
  if (kbSearch === undefined) return [];
  if (!kbSearch || typeof kbSearch !== "object" || Array.isArray(kbSearch)) return ["tools.kbSearch must be an object"];
  const issues: string[] = [];
  const settings = kbSearch as Record<string, unknown>;
  for (const key of Object.keys(settings)) if (key !== "enabled") issues.push(`tools.kbSearch.${key} is not a setting`);
  if (settings.enabled !== undefined && typeof settings.enabled !== "boolean") issues.push("tools.kbSearch.enabled must be true or false");
  return issues;
}

/** The kb_search settings with their defaults, as the gateway uses them. */
export function kbSearchSettings(config: MindStoneConfig | undefined): { enabled: boolean } {
  const kbSearch = (config as { tools?: { kbSearch?: MindStoneKbSearchToolConfig } } | undefined)?.tools?.kbSearch;
  return { enabled: kbSearch?.enabled !== false };
}
