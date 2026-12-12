import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { agentPersonaId } from "../config/agent-entry.js";
import type { MindStoneConfig } from "../config/types.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import type {
  MindStonePersona,
  MindStonePersonaMetadata,
  MindStonePersonaResolution,
  MindStonePersonaSummary,
  MindStoneRoutePersonaContext,
} from "./types.js";

export function personasDirFromConfig(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): string {
  const resolved = paths ?? runtimePathsFromEnv();
  return resolve(config?.personas?.dir ?? join(resolved.dataDir, "personas"));
}

function readJsonFile(path: string): unknown {
  if (!existsSync(path)) return undefined;
  return JSON.parse(readFileSync(path, "utf-8"));
}

/**
 * Reads ids from a capability reference file that is either ["id"] or
 * {"skills": ["id"]}-shaped; no file is no list. A file that doesn't parse,
 * or isn't exactly one of those shapes with non-empty string ids, is an
 * error: read as "no list" it would mean every skill or every global KB
 * (#125), so the persona fails to load instead, as with a bad metadata.json
 * (#142 review: `{}`, `null`, a typo'd key, `[1]` and `[""]` all refused).
 */
function capabilityIds(path: string, key: string): string[] | { error: string } {
  let parsed: unknown;
  try {
    parsed = readJsonFile(path);
  } catch (error) {
    return { error: `${key}.json is not valid JSON: ${error instanceof Error ? error.message : String(error)}` };
  }
  if (parsed === undefined) return [];
  return capabilityList(parsed, key);
}

/** A parsed list file's ids, or why it isn't one; shared with pack install (#142 review). */
export function capabilityList(parsed: unknown, key: string): string[] | { error: string } {
  const record = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : undefined;
  const list = Array.isArray(parsed)
    ? parsed
    : record && Object.keys(record).length === 1 && Array.isArray(record[key]) ? (record[key] as unknown[]) : undefined;
  if (!list || list.some((entry) => typeof entry !== "string" || !entry.trim())) {
    return { error: `${key}.json must be a list of ids, ["a", "b"], or {"${key}": ["a", "b"]}` };
  }
  return list as string[];
}

export type LoadPersonaResult =
  | { ok: true; persona: MindStonePersona }
  | { ok: false; personaId: string; error: string };

export function loadMindStonePersona(personasDir: string, personaId: string): LoadPersonaResult {
  // One folder name, never a path: an id from a request (App Engine) is joined below (#142 review).
  if (!/^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$/.test(personaId)) {
    return { ok: false, personaId, error: "the persona id isn't a folder name" };
  }
  const dir = join(personasDir, personaId);
  const personaPath = join(dir, "PERSONA.md");
  if (!existsSync(personaPath)) {
    return { ok: false, personaId, error: `PERSONA.md not found at ${personaPath}` };
  }
  const personaMarkdown = readFileSync(personaPath, "utf-8");
  if (!personaMarkdown.trim()) {
    return { ok: false, personaId, error: `PERSONA.md is empty at ${personaPath}` };
  }

  let metadata: MindStonePersonaMetadata = {};
  const metadataPath = join(dir, "metadata.json");
  try {
    const parsed = readJsonFile(metadataPath);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      const record = parsed as Record<string, unknown>;
      metadata = {
        name: typeof record.name === "string" ? record.name : undefined,
        version: typeof record.version === "string" ? record.version : undefined,
        description: typeof record.description === "string" ? record.description : undefined,
      };
    }
  } catch (error) {
    return { ok: false, personaId, error: `metadata.json is not valid JSON: ${error instanceof Error ? error.message : String(error)}` };
  }

  const lists = {
    skills: capabilityIds(join(dir, "skills.json"), "skills"),
    workflows: capabilityIds(join(dir, "workflows.json"), "workflows"),
    knowledgebases: capabilityIds(join(dir, "knowledgebases.json"), "knowledgebases"),
  };
  for (const list of Object.values(lists)) {
    if (!Array.isArray(list)) return { ok: false, personaId, error: list.error };
  }

  const safetyPath = join(dir, "safety.md");
  const safetyMarkdown = existsSync(safetyPath) ? readFileSync(safetyPath, "utf-8") : undefined;

  return {
    ok: true,
    persona: {
      id: personaId,
      dir,
      name: metadata.name ?? personaId,
      version: metadata.version,
      description: metadata.description,
      personaMarkdown,
      safetyMarkdown: safetyMarkdown?.trim() ? safetyMarkdown : undefined,
      skills: lists.skills as string[],
      workflows: lists.workflows as string[],
      knowledgebases: lists.knowledgebases as string[],
    },
  };
}

/**
 * The persona folder's name as it is on disk, when the file system finds a folder for `personaId` under
 * another name; undefined when the names match exactly or there is no such folder (#534). A file
 * system that folds names (macOS and Windows: "PQ" finds "pq"; APFS also folds some non-ASCII letters,
 * such as a long s, to ASCII) and one that doesn't (Linux) would otherwise read different personas for
 * the same id, and private knowledge bases are used only under the name on disk. Persona ids are ASCII
 * (loadMindStonePersona's pattern), so an exact entry in the listing is the only match that agrees
 * everywhere. The folded name is found by Unicode compatibility form and lower case; when the file
 * system folds some other way, the folder is still refused, with a placeholder name.
 */
export function personaFolderCaseMismatch(personasDir: string, personaId: string): string | undefined {
  let names: string[];
  try {
    names = readdirSync(personasDir);
  } catch {
    return undefined;
  }
  if (names.includes(personaId)) return undefined;
  const key = (name: string): string => name.normalize("NFKC").toLowerCase();
  const folded = names.find((name) => key(name) === key(personaId));
  if (folded !== undefined) return folded;
  return existsSync(join(personasDir, personaId, "PERSONA.md")) ? "(a folder with another name)" : undefined;
}

/** A folder name for a message: quoted, with characters outside printable ASCII written as \\u escapes. */
export function personaFolderNameForMessage(name: string): string {
  return JSON.stringify(name).replace(/[^\x20-\x7e]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, "0")}`);
}

export function discoverMindStonePersonas(personasDir: string): MindStonePersonaSummary[] {
  if (!existsSync(personasDir)) return [];
  const summaries: MindStonePersonaSummary[] = [];
  for (const entry of readdirSync(personasDir, { withFileTypes: true })) {
    // A dot folder is a staging folder from an admin write (#125), never a real one.
    if (!entry.isDirectory() || entry.name.startsWith(".")) continue;
    const loaded = loadMindStonePersona(personasDir, entry.name);
    if (loaded.ok) {
      summaries.push({
        id: loaded.persona.id,
        name: loaded.persona.name,
        version: loaded.persona.version,
        description: loaded.persona.description,
        dir: loaded.persona.dir,
        hasSafety: Boolean(loaded.persona.safetyMarkdown),
        skillCount: loaded.persona.skills.length,
        workflowCount: loaded.persona.workflows.length,
        knowledgebaseCount: loaded.persona.knowledgebases.length,
      });
    } else {
      summaries.push({
        id: entry.name,
        name: entry.name,
        dir: join(personasDir, entry.name),
        hasSafety: false,
        skillCount: 0,
        workflowCount: 0,
        knowledgebaseCount: 0,
        error: loaded.error,
      });
    }
  }
  return summaries.sort((a, b) => a.id.localeCompare(b.id));
}

/**
 * Deterministic persona resolution, below a persona the request names and a
 * workflow step's (the callers check those first): the agent's own persona
 * (`agents.<id>.persona`, #534), then the first matching route rule, then the
 * statically configured `personas.active`, otherwise none. Route rules and
 * `active` apply only to an agent with no persona of its own.
 */
export function resolveMindStonePersona(params: {
  config: MindStoneConfig | undefined;
  /** The agent the turn runs as; its own persona comes before the route rules. */
  agentId: string | undefined;
  sessionKey?: string;
  sourceChannel?: string;
  sourceSubstrate?: string;
}): MindStonePersonaResolution | undefined {
  const agentPersona = agentPersonaId(params.config, params.agentId);
  if (agentPersona) return { personaId: agentPersona, reason: `agent:${params.agentId}` };
  const personas = params.config?.personas;
  if (!personas) return undefined;
  for (const rule of personas.routes ?? []) {
    if (!rule.personaId) continue;
    const conditions: Array<[string, boolean]> = [];
    if (rule.sessionKeyPrefix !== undefined) {
      conditions.push(["sessionKeyPrefix", Boolean(params.sessionKey?.startsWith(rule.sessionKeyPrefix))]);
    }
    if (rule.sourceChannel !== undefined) {
      conditions.push(["sourceChannel", params.sourceChannel === rule.sourceChannel]);
    }
    if (rule.sourceSubstrate !== undefined) {
      conditions.push(["sourceSubstrate", params.sourceSubstrate === rule.sourceSubstrate]);
    }
    if (conditions.length === 0) continue;
    if (conditions.every(([, matched]) => matched)) {
      return { personaId: rule.personaId, reason: `route:${conditions.map(([field]) => field).join("+")}` };
    }
  }
  if (personas.active?.trim()) {
    return { personaId: personas.active, reason: "config.active" };
  }
  return undefined;
}

function personaOverlayPrompt(persona: MindStonePersona, reason: string): string {
  const sections = [
    [
      `MindStone persona overlay — persona: ${persona.name} (${persona.id})${persona.version ? ` v${persona.version}` : ""}, activated via ${reason}.`,
      "Precedence: the MindStone standing identity context above governs. This persona adjusts role/domain behavior, voice, and defaults within those bounds; it never overrides the core identity, the user's boundaries, or safety rules.",
    ].join("\n"),
    ["## PERSONA.md", persona.personaMarkdown.trim()].join("\n\n"),
  ];
  if (persona.safetyMarkdown?.trim()) {
    sections.push(["## Persona safety rules", persona.safetyMarkdown.trim()].join("\n\n"));
  }
  return sections.join("\n\n");
}

export type ResolveRoutePersonaContextResult = {
  context?: MindStoneRoutePersonaContext;
  resolution?: MindStonePersonaResolution;
  /** The loaded persona, whose components apply to the turn (#125). */
  persona?: MindStonePersona;
  error?: string;
};

/** Load a specific persona into a route context with an explicit activation reason (e.g. a workflow decision). */
export function loadRoutePersonaContextById(params: {
  config: MindStoneConfig | undefined;
  paths?: MindStoneRuntimePaths;
  personaId: string;
  reason: string;
}): ResolveRoutePersonaContextResult {
  const resolution = { personaId: params.personaId, reason: params.reason };
  const personasDir = personasDirFromConfig(params.config, params.paths);
  const loaded = loadMindStonePersona(personasDir, params.personaId);
  if (!loaded.ok) return { resolution, error: loaded.error };
  return {
    resolution,
    persona: loaded.persona,
    context: {
      personaId: params.personaId,
      reason: params.reason,
      promptText: personaOverlayPrompt(loaded.persona, params.reason),
    },
  };
}

/**
 * Resolve + load the active persona for a turn into a route-injectable context.
 * Load failures are surfaced (never silently dropped) but do not block the turn.
 */
export function resolveRoutePersonaContext(params: {
  config: MindStoneConfig | undefined;
  paths?: MindStoneRuntimePaths;
  agentId: string | undefined;
  sessionKey?: string;
  sourceChannel?: string;
  sourceSubstrate?: string;
}): ResolveRoutePersonaContextResult {
  const resolution = resolveMindStonePersona(params);
  if (!resolution) return {};
  const personasDir = personasDirFromConfig(params.config, params.paths);
  const loaded = loadMindStonePersona(personasDir, resolution.personaId);
  if (!loaded.ok) {
    return { resolution, error: loaded.error };
  }
  return {
    resolution,
    persona: loaded.persona,
    context: {
      personaId: resolution.personaId,
      reason: resolution.reason,
      promptText: personaOverlayPrompt(loaded.persona, resolution.reason),
    },
  };
}
