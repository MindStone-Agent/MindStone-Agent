/**
 * The web tools' settings (#342 item 2): `web_search` and `web_fetch`, gateway built-ins offered on
 * owner turns. Defaults: on for the owner; `web_fetch` always, `web_search` only when a search
 * provider is set; any public site, unless `fetchAllow` narrows it; the classification ceiling is the
 * policy's lowest level. Turning the tools off is free (the Console's switch); turning them on again,
 * other audiences, the provider and the list need the advanced permission (admin-api.ts).
 */
import type { MindStoneConfig } from "../config/types.js";

export const WEB_SEARCH_PROVIDERS = ["searxng", "brave"] as const;
export type WebSearchProvider = (typeof WEB_SEARCH_PROVIDERS)[number];
export const WEB_TOOL_AUDIENCES = ["owner", "non_owner", "tenant"] as const;
export type WebToolAudience = (typeof WEB_TOOL_AUDIENCES)[number];

export type MindStoneWebToolsConfig = {
  /** On by default; false takes both tools away from every turn. */
  enabled?: boolean;
  /** Who gets the tools; the owner only when left out. */
  audiences?: WebToolAudience[];
  /** When set, web_fetch reaches only these sites (`example.com`, or `*.example.com` for names under it). */
  fetchAllow?: string[];
  /** The classification ceiling: a turn above this level isn't offered the tools. The policy's lowest level when left out. */
  maxLevel?: string;
  /** The search provider; without one, only web_fetch is offered. */
  search?: {
    provider?: WebSearchProvider;
    /** SearXNG: the instance's base URL (its JSON API must be enabled). Brave: left out (api.search.brave.com). */
    url?: string;
    /**
     * Brave: the stored secret holding the API key, as `secrets/<name>` (POST /admin/secrets/<name>
     * answers with this tokenFile). Only a stored secret: never any other file.
     */
    tokenFile?: string;
  };
};

/** A stored secret as a tokenFile: `secrets/<name>`, the name as POST /admin/secrets takes it. */
const SECRET_TOKEN_FILE = /^secrets\/[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

/** The stored secret's name in a `secrets/<name>` tokenFile, else undefined. */
export function webSearchSecretName(tokenFile: string | undefined): string | undefined {
  return typeof tokenFile === "string" && SECRET_TOKEN_FILE.test(tokenFile) ? tokenFile.slice("secrets/".length) : undefined;
}

/** What is wrong with the web tools' settings; empty when nothing is. Level names are checked against the policy elsewhere. */
export function webToolsConfigIssues(tools: unknown): string[] {
  if (tools === undefined) return [];
  if (!tools || typeof tools !== "object" || Array.isArray(tools)) return ["tools must be an object"];
  const web: unknown = (tools as { web?: unknown }).web;
  if (web === undefined) return [];
  if (!web || typeof web !== "object" || Array.isArray(web)) return ["tools.web must be an object"];
  const issues: string[] = [];
  const w = web as Record<string, unknown>;
  const known = new Set(["enabled", "audiences", "fetchAllow", "maxLevel", "search"]);
  for (const key of Object.keys(w)) if (!known.has(key)) issues.push(`tools.web.${key} is not a setting`);
  if (w.enabled !== undefined && typeof w.enabled !== "boolean") issues.push("tools.web.enabled must be true or false");
  if (w.audiences !== undefined) {
    if (!Array.isArray(w.audiences) || w.audiences.some((entry) => !(WEB_TOOL_AUDIENCES as readonly unknown[]).includes(entry))) {
      issues.push(`tools.web.audiences must be a list of ${WEB_TOOL_AUDIENCES.join(", ")}`);
    }
  }
  if (w.fetchAllow !== undefined) {
    if (!Array.isArray(w.fetchAllow) || w.fetchAllow.length > 500 || w.fetchAllow.some((entry) => typeof entry !== "string" || !webAllowEntryShape(entry))) {
      issues.push("tools.web.fetchAllow must be a list of site names (example.com or *.example.com), at most 500");
    }
  }
  if (w.maxLevel !== undefined && (typeof w.maxLevel !== "string" || !/^[a-z][a-z0-9_-]{0,31}$/.test(w.maxLevel))) issues.push("tools.web.maxLevel must be a classification level id");
  if (w.search !== undefined) {
    if (!w.search || typeof w.search !== "object" || Array.isArray(w.search)) issues.push("tools.web.search must be an object");
    else {
      const search = w.search as Record<string, unknown>;
      for (const key of Object.keys(search)) if (!["provider", "url", "tokenFile"].includes(key)) issues.push(`tools.web.search.${key} is not a setting`);
      if (search.provider !== undefined && !(WEB_SEARCH_PROVIDERS as readonly unknown[]).includes(search.provider)) issues.push(`tools.web.search.provider must be one of ${WEB_SEARCH_PROVIDERS.join(", ")}`);
      if (search.url !== undefined && (typeof search.url !== "string" || !searchUrlShape(search.url))) issues.push("tools.web.search.url must be an http or https URL with no user name, password, query or fragment");
      if (search.tokenFile !== undefined && (typeof search.tokenFile !== "string" || !SECRET_TOKEN_FILE.test(search.tokenFile))) issues.push("tools.web.search.tokenFile must be a stored secret, as secrets/<name>");
      if (search.provider === "searxng" && search.url === undefined) issues.push("tools.web.search.url is needed for SearXNG");
      if (search.provider === "brave" && search.tokenFile === undefined) issues.push("tools.web.search.tokenFile (a stored secret holding the Brave API key, as secrets/<name>) is needed for Brave");
      if (search.provider === "brave" && search.url !== undefined) issues.push("tools.web.search.url is for SearXNG; Brave's address is fixed");
    }
  }
  return issues;
}

function webAllowEntryShape(entry: string): boolean {
  const host = entry.trim().startsWith("*.") ? entry.trim().slice(2) : entry.trim();
  return host.length > 0 && host.length <= 253 && /^[a-z0-9.-]+$/i.test(host) && host.includes(".");
}

function searchUrlShape(raw: string): boolean {
  try {
    const url = new URL(raw);
    return (url.protocol === "http:" || url.protocol === "https:") && !url.username && !url.password && !url.search && !url.hash && raw.length <= 500;
  } catch {
    return false;
  }
}

/** The web tools' settings with their defaults, as the gateway uses them. */
export function webToolsSettings(config: MindStoneConfig | undefined): {
  enabled: boolean;
  audiences: WebToolAudience[];
  fetchAllow: string[] | null;
  maxLevel: string | undefined;
  search: { provider: WebSearchProvider; url?: string; secret?: string } | null;
} {
  const web = (config as { tools?: { web?: MindStoneWebToolsConfig } } | undefined)?.tools?.web;
  const provider = web?.search?.provider;
  return {
    enabled: web?.enabled !== false,
    audiences: Array.isArray(web?.audiences) ? [...web.audiences] : ["owner"],
    fetchAllow: Array.isArray(web?.fetchAllow) ? [...web.fetchAllow] : null,
    maxLevel: web?.maxLevel,
    search: provider ? { provider, ...(web?.search?.url ? { url: web.search.url } : {}), ...(webSearchSecretName(web?.search?.tokenFile) ? { secret: webSearchSecretName(web?.search?.tokenFile) } : {}) } : null,
  };
}
