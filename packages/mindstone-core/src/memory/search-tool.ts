/**
 * The on-demand memory tools (#120): `mindstone_memory_search` and
 * `mindstone_memory_read`, one definition for both surfaces that offer them.
 * The Pi adapter registers them in the terminal; the gateway adds them to an
 * owner's turn on the pi-session route (never a non-owner's or a tenant's).
 * The caller decides where memory comes from (`provider`, `documents`); the
 * tool only narrows and formats, so it never reaches further than the
 * provider it is given.
 *
 * Search filters: `since`/`until` (ISO dates or relative phrases, resolved in
 * one time zone), `kind` (memory, lesson, journal, conversation, mapped to the
 * store's record kinds below) and `limit`. With no query text and a filter,
 * it lists what passes the filters, newest first ("what did we talk about
 * last week"). Output is model-facing: every snippet and read goes through
 * the same secret masking as the recall index.
 */
import { statSync } from "node:fs";
import { basename } from "node:path";
import { scopeMatchesRecallFilter } from "../app-engine/types.js";
import { redactSecrets } from "./redact.js";
import { logRecallUsage } from "./recall-usage.js";
import type { MemoryDocument, MemoryHit, MemoryKind, MemoryRecallProvider } from "./types.js";

export const MEMORY_SEARCH_TOOL_NAME = "mindstone_memory_search";
export const MEMORY_READ_TOOL_NAME = "mindstone_memory_read";
export const MEMORY_TOOL_NAMES = [MEMORY_SEARCH_TOOL_NAME, MEMORY_READ_TOOL_NAME] as const;
/** Results shown when `limit` is not given. */
export const MEMORY_SEARCH_DEFAULT_LIMIT = 5;
/** The most results one search shows, whatever `limit` asks for. */
export const MEMORY_SEARCH_MAX_LIMIT = 20;
/** The search output's size budget in characters: results that don't fit are left out, and counted. */
export const MEMORY_SEARCH_MAX_OUTPUT_CHARS = 8000;
/** Candidates asked of the provider before the tool's own filters run; the left-out count is "at least" when this many came back. */
export const MEMORY_SEARCH_CANDIDATES = 200;
const SNIPPET_CHARS = 360;

export const MEMORY_SEARCH_KINDS = ["memory", "lesson", "journal", "conversation"] as const;
export type MemorySearchKind = (typeof MEMORY_SEARCH_KINDS)[number];

/**
 * The tool's kinds as the store's record kinds (types.ts MemoryKind):
 * - conversation: chat transcripts ("transcript")
 * - journal: journal files ("journal")
 * - memory: every other record: memory files, MEMORY.md, LOG.md, identity, docs, wiki, checkpoints, KB-typed files
 * - lesson: the store has no lesson record type, so it matches nothing (a clear empty result, not an error)
 */
export const MEMORY_SEARCH_KIND_MAP: Readonly<Record<MemorySearchKind, readonly MemoryKind[]>> = {
  memory: ["identity", "doc", "wiki", "checkpoint", "log", "index", "kb", "custom"],
  lesson: [],
  journal: ["journal"],
  conversation: ["transcript"],
};

export type MemoryToolResult = { content: Array<{ type: "text"; text: string }>; details?: Record<string, unknown> };

/** A tool as both Pi surfaces take it (registerTool, customTools). */
export type MemoryToolDefinition = {
  name: string;
  label: string;
  description: string;
  promptSnippet?: string;
  promptGuidelines?: string[];
  parameters: unknown;
  execute(toolCallId: string, params: Record<string, unknown>, signal?: AbortSignal): Promise<MemoryToolResult>;
};

export type MemoryToolsOptions = {
  /** Where search looks, resolved on each call. Undefined: no memory to search. */
  provider: () => MemoryRecallProvider | undefined;
  /** The documents read may open, resolved on each call. Nothing outside them is read. */
  documents: () => MemoryDocument[];
  /** The zone relative dates resolve in (default: memorySearchTimeZone()). */
  timeZone?: string;
  /** The clock relative dates resolve against (a smoke freezes it). */
  now?: () => Date;
  agentId?: string;
};

/** The zone relative dates resolve in: the process's TZ when it names a valid zone, else UTC. */
export function memorySearchTimeZone(env: NodeJS.ProcessEnv = process.env): string {
  const zone = env.TZ?.trim();
  if (zone) {
    try {
      new Intl.DateTimeFormat("en-US", { timeZone: zone });
      return zone;
    } catch {
      // Not a zone Intl knows: UTC.
    }
  }
  return "UTC";
}

const formatters = new Map<string, Intl.DateTimeFormat>();
function zoneFormatter(timeZone: string): Intl.DateTimeFormat {
  let formatter = formatters.get(timeZone);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat("en-US", {
      timeZone,
      hourCycle: "h23",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      weekday: "short",
    });
    formatters.set(timeZone, formatter);
  }
  return formatter;
}

type ZoneParts = { year: number; month: number; day: number; hour: number; minute: number; second: number; isoWeekday: number };
const WEEKDAYS: Record<string, number> = { Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6, Sun: 7 };

function zoneParts(ms: number, timeZone: string): ZoneParts {
  const parts = Object.fromEntries(zoneFormatter(timeZone).formatToParts(new Date(ms)).map((part) => [part.type, part.value]));
  return {
    year: Number(parts.year),
    month: Number(parts.month),
    day: Number(parts.day),
    hour: Number(parts.hour) % 24,
    minute: Number(parts.minute),
    second: Number(parts.second),
    isoWeekday: WEEKDAYS[parts.weekday] ?? 1,
  };
}

/** The zone's offset from UTC at an instant, in ms. */
function zoneOffset(ms: number, timeZone: string): number {
  const p = zoneParts(ms, timeZone);
  return Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - Math.floor(ms / 1000) * 1000;
}

/** Midnight that starts a calendar day in the zone, as a UTC instant. Day and month may overflow (Date.UTC carries them). */
function zoneDayStart(year: number, month: number, day: number, timeZone: string): number {
  const guess = Date.UTC(year, month - 1, day);
  const offset = zoneOffset(guess, timeZone);
  const first = guess - offset;
  const corrected = zoneOffset(first, timeZone);
  return corrected === offset ? first : guess - corrected;
}

export type MemoryDateRange = { start: number; end: number };

const RELATIVE_PHRASES = "today, yesterday, this week, last week, this month, last month, N days ago";

/**
 * A date phrase as a range of instants [start, end) in the zone. ISO dates
 * (2026-11-30) are that whole day; ISO date-times with Z or an offset are that
 * instant. Weeks start on Monday. "since" takes the range's start, "until" its
 * end, so `since: "last week", until: "last week"` is exactly last week.
 */
export function resolveMemoryDateRange(value: string, options: { now: Date; timeZone: string }): MemoryDateRange | { error: string } {
  const phrase = value.trim().toLowerCase().replace(/\s+/g, " ");
  const { timeZone } = options;
  const today = zoneParts(options.now.getTime(), timeZone);
  const day = (offsetDays: number) => zoneDayStart(today.year, today.month, today.day + offsetDays, timeZone);
  const weekStart = 1 - today.isoWeekday;
  switch (phrase) {
    case "today":
      return { start: day(0), end: day(1) };
    case "yesterday":
      return { start: day(-1), end: day(0) };
    case "this week":
      return { start: day(weekStart), end: day(weekStart + 7) };
    case "last week":
      return { start: day(weekStart - 7), end: day(weekStart) };
    case "this month":
      return { start: zoneDayStart(today.year, today.month, 1, timeZone), end: zoneDayStart(today.year, today.month + 1, 1, timeZone) };
    case "last month":
      return { start: zoneDayStart(today.year, today.month - 1, 1, timeZone), end: zoneDayStart(today.year, today.month, 1, timeZone) };
    default:
      break;
  }
  const ago = /^(\d{1,4}) days? ago$/.exec(phrase);
  if (ago) {
    const n = Number(ago[1]);
    return { start: day(-n), end: day(-n + 1) };
  }
  const isoDay = /^(\d{4})-(\d{2})-(\d{2})$/.exec(phrase);
  if (isoDay) {
    const [year, month, date] = [Number(isoDay[1]), Number(isoDay[2]), Number(isoDay[3])];
    const check = new Date(Date.UTC(year, month - 1, date));
    if (check.getUTCFullYear() === year && check.getUTCMonth() === month - 1 && check.getUTCDate() === date) {
      return { start: zoneDayStart(year, month, date, timeZone), end: zoneDayStart(year, month, date + 1, timeZone) };
    }
  }
  if (/^\d{4}-\d{2}-\d{2}t\d{2}:\d{2}(:\d{2}(\.\d{1,9})?)?(z|[+-]\d{2}:\d{2})$/.test(phrase)) {
    const at = Date.parse(value.trim());
    if (Number.isFinite(at)) return { start: at, end: at };
  }
  return { error: `couldn't read '${value}' as a date. Use an ISO date (2026-11-30), an ISO date-time with Z or an offset, or one of: ${RELATIVE_PHRASES}` };
}

/** "2026-11-25 14:03" in the zone. */
export function formatMemoryDate(ms: number, timeZone: string, withTime = true): string {
  const p = zoneParts(ms, timeZone);
  const pad = (n: number) => String(n).padStart(2, "0");
  const date = `${p.year}-${pad(p.month)}-${pad(p.day)}`;
  return withTime ? `${date} ${pad(p.hour)}:${pad(p.minute)}` : date;
}

function truncateSnippet(text: string, maxChars = SNIPPET_CHARS): string {
  const normalized = text.replace(/\s+/g, " ").trim();
  return normalized.length <= maxChars ? normalized : `${normalized.slice(0, maxChars - 1).trimEnd()}…`;
}

export function resolveMemorySearchLimit(value: unknown): number {
  const parsed = typeof value === "number" ? value : typeof value === "string" ? Number.parseInt(value, 10) : Number.NaN;
  return Number.isFinite(parsed) && parsed > 0 ? Math.min(Math.floor(parsed), MEMORY_SEARCH_MAX_LIMIT) : MEMORY_SEARCH_DEFAULT_LIMIT;
}

function searchKindOf(kind: MemoryKind): MemorySearchKind {
  if (kind === "transcript") return "conversation";
  if (kind === "journal") return "journal";
  return "memory";
}

/** A record's date: the stored one; else a journal's date in its file name; else its file's last change. */
function recordDate(hit: MemoryHit, timeZone: string): { at: number; source: "stored" | "journal file name" | "file modified" } | undefined {
  const stored = typeof hit.metadata?.sourceTimestamp === "string" ? hit.metadata.sourceTimestamp : hit.timestamp;
  const storedAt = stored ? Date.parse(stored) : Number.NaN;
  if (Number.isFinite(storedAt)) return { at: storedAt, source: "stored" };
  if (hit.kind === "journal" && hit.path) {
    const named = /(\d{4})-(\d{2})-(\d{2})/.exec(basename(hit.path));
    if (named) return { at: zoneDayStart(Number(named[1]), Number(named[2]), Number(named[3]), timeZone), source: "journal file name" };
  }
  if (hit.path) {
    try {
      return { at: statSync(hit.path).mtimeMs, source: "file modified" };
    } catch {
      // Gone since it was indexed: no date.
    }
  }
  return undefined;
}

/**
 * Where a conversation hit came from. The gateway keeps no conversation
 * titles (#205 writes a title for the Console and stores nothing), so this is
 * the conversation's id: a Console conversation's own id, else the session key.
 */
export function memoryConversationLabel(sessionKey: unknown): string | undefined {
  if (typeof sessionKey !== "string" || !sessionKey) return undefined;
  const consoleKey = /^agent:console:console:[^:]+:([^:]+)$/.exec(sessionKey);
  if (consoleKey) {
    try {
      return decodeURIComponent(consoleKey[1]);
    } catch {
      return consoleKey[1];
    }
  }
  return sessionKey;
}

type Dated = { hit: MemoryHit; date?: { at: number; source: string } };

function formatResult(entry: Dated, index: number, timeZone: string): string {
  const { hit, date } = entry;
  const kind = searchKindOf(hit.kind);
  const when = date ? `${formatMemoryDate(date.at, timeZone, date.source !== "journal file name")}${date.source === "stored" ? "" : ` (${date.source})`}` : "no date";
  const relativePath = typeof hit.metadata?.relativePath === "string" ? hit.metadata.relativePath : undefined;
  const where = kind === "conversation"
    ? `conversation ${memoryConversationLabel(hit.metadata?.sessionKey) ?? hit.sourceId} (id; no title stored)${typeof hit.metadata?.role === "string" ? ` · ${hit.metadata.role}` : ""}`
    : `${redactSecrets(hit.title ?? relativePath ?? hit.id)} · read id: ${relativePath ?? hit.id}`;
  return [`${index + 1}. [${kind}] ${when} · ${where}`, `   ${truncateSnippet(redactSecrets(hit.text))}`].join("\n");
}

function textResult(text: string, details?: Record<string, unknown>): MemoryToolResult {
  return { content: [{ type: "text", text }], details };
}

export const MEMORY_SEARCH_PARAMETERS_SCHEMA = {
  type: "object",
  properties: {
    query: { type: "string", description: "What to look for. May be left out when since, until or kind is given: then everything that passes the filters is listed, newest first." },
    since: { type: "string", description: `Only records dated at or after this: an ISO date (2026-11-30), an ISO date-time with Z or an offset, or one of: ${RELATIVE_PHRASES}. A phrase counts from the start of its range.` },
    until: { type: "string", description: "Only records dated before the end of this: same forms as since. A phrase counts to the end of its range, so since and until both \"last week\" means last week." },
    kind: { type: "string", enum: [...MEMORY_SEARCH_KINDS], description: "Only this kind: memory (memory files, MEMORY.md, LOG.md), journal, conversation (past chats), lesson (this store has none; returns nothing)." },
    limit: { type: "number", description: `Results to show. Defaults to ${MEMORY_SEARCH_DEFAULT_LIMIT}; at most ${MEMORY_SEARCH_MAX_LIMIT}.` },
  },
  additionalProperties: false,
};

export const MEMORY_READ_PARAMETERS_SCHEMA = {
  type: "object",
  properties: {
    id: { type: "string", description: "Memory document id, title, absolute path, or runtime-relative path." },
  },
  required: ["id"],
  additionalProperties: false,
};

export type MemorySearchParams = { query?: unknown; since?: unknown; until?: unknown; kind?: unknown; limit?: unknown };

/** One search, as the tool runs it. Exported so a surface can run it without the tool wrapper. */
export async function runMemorySearch(params: MemorySearchParams, options: MemoryToolsOptions): Promise<MemoryToolResult> {
  const timeZone = options.timeZone ?? memorySearchTimeZone();
  const now = options.now?.() ?? new Date();
  const query = typeof params.query === "string" ? params.query.trim() : "";
  const limit = resolveMemorySearchLimit(params.limit);
  const kindValue = typeof params.kind === "string" && params.kind.trim() ? params.kind.trim().toLowerCase() : undefined;
  if (kindValue !== undefined && !(MEMORY_SEARCH_KINDS as readonly string[]).includes(kindValue)) {
    return textResult(`kind must be one of: ${MEMORY_SEARCH_KINDS.join(", ")}`, { error: "invalid_kind", kind: params.kind });
  }
  const kind = kindValue as MemorySearchKind | undefined;
  const bounds: { since?: MemoryDateRange; until?: MemoryDateRange } = {};
  for (const edge of ["since", "until"] as const) {
    const raw = params[edge];
    if (raw === undefined || raw === null || (typeof raw === "string" && !raw.trim())) continue;
    if (typeof raw !== "string") return textResult(`${edge} must be a string`, { error: `invalid_${edge}` });
    const range = resolveMemoryDateRange(raw, { now, timeZone });
    if ("error" in range) return textResult(`${edge}: ${range.error}`, { error: `invalid_${edge}`, value: raw });
    bounds[edge] = range;
  }
  const since = bounds.since?.start;
  const until = bounds.until?.end;
  if (since !== undefined && until !== undefined && since >= until) {
    return textResult("since is not before until: nothing can match. Check the dates.", { error: "empty_range" });
  }
  if (!query && since === undefined && until === undefined && kind === undefined) {
    return textResult("query is required (or give since, until or kind to list records newest first)", { error: "missing_query" });
  }
  const filterLine = [
    kind ? `kind ${kind}` : undefined,
    since !== undefined ? `since ${formatMemoryDate(since, timeZone)}` : undefined,
    until !== undefined ? `before ${formatMemoryDate(until, timeZone)}` : undefined,
  ].filter(Boolean).join(", ");
  const header = [
    query ? `MindStone memory search: ${query}` : "MindStone memory search (no query: newest first)",
    `Filters: ${filterLine || "none"} (dates in ${timeZone})`,
  ];
  const details: Record<string, unknown> = { query, kind, since: since !== undefined ? new Date(since).toISOString() : undefined, until: until !== undefined ? new Date(until).toISOString() : undefined, timeZone, limit };

  if (kind === "lesson") {
    return textResult([...header, "", "No results: this memory store has no lesson records. It holds memory files, journals and conversations (kind memory, journal or conversation)."].join("\n"), { ...details, hits: 0, shown: 0, unsupportedKind: "lesson" });
  }
  const provider = options.provider();
  if (!provider) {
    return textResult([...header, "", "No MindStone memory provider is available. Run memory backfill or add memory files first."].join("\n"), { ...details, hits: 0, shown: 0, provider: undefined });
  }
  const kinds = kind ? MEMORY_SEARCH_KIND_MAP[kind] : undefined;
  const raw = await provider.search({
    text: query,
    limit: MEMORY_SEARCH_CANDIDATES,
    ...(options.agentId ? { agentId: options.agentId } : {}),
    search: {
      ...(kinds ? { kinds } : {}),
      ...(since !== undefined ? { since: new Date(since).toISOString() } : {}),
      ...(until !== undefined ? { until: new Date(until).toISOString() } : {}),
      ...(query ? {} : { browse: true }),
    },
  });
  // Every hit is checked again here: a provider may not apply the filters (or apply only some).
  const seen = new Set<string>();
  const matched: Dated[] = [];
  for (const hit of raw) {
    if (seen.has(hit.chunkId)) continue;
    seen.add(hit.chunkId);
    // The owner's unscoped view, as auto-recall's: a scoped (tenant) record never surfaces.
    if (!scopeMatchesRecallFilter(hit.metadata?.scope as Record<string, unknown> | undefined, undefined)) continue;
    if (kinds && !kinds.includes(hit.kind)) continue;
    const date = recordDate(hit, timeZone);
    if (since !== undefined || until !== undefined) {
      if (!date) continue;
      if (since !== undefined && date.at < since) continue;
      if (until !== undefined && date.at >= until) continue;
    }
    matched.push({ hit, date });
  }
  if (!query) matched.sort((a, b) => (b.date?.at ?? 0) - (a.date?.at ?? 0) || a.hit.chunkId.localeCompare(b.hit.chunkId));

  const sections: string[] = [];
  let used = header.join("\n").length + 200;
  let trimmedBy: "limit" | "size" | undefined;
  for (const entry of matched) {
    if (sections.length >= limit) {
      trimmedBy = "limit";
      break;
    }
    const section = formatResult(entry, sections.length, timeZone);
    if (sections.length > 0 && used + section.length + 1 > MEMORY_SEARCH_MAX_OUTPUT_CHARS) {
      trimmedBy = "size";
      break;
    }
    sections.push(section);
    used += section.length + 1;
  }
  const shown = sections.length;
  const leftOut = matched.length - shown;
  const atLeast = raw.length >= MEMORY_SEARCH_CANDIDATES;
  const windowFull = raw.some((hit) => hit.metadata?.candidateWindowFull === true);
  const lines = [
    ...header,
    `Provider: ${provider.id}`,
    `Results: ${shown} shown of ${atLeast ? "at least " : ""}${matched.length} matched`,
    "",
    ...(shown ? sections : ["No results."]),
  ];
  if (leftOut > 0) {
    lines.push(
      "",
      `${atLeast ? "At least " : ""}${leftOut} more result${leftOut === 1 ? "" : "s"} left out ${trimmedBy === "size" ? `to keep this under ${MEMORY_SEARCH_MAX_OUTPUT_CHARS} characters` : `by limit ${limit}`}. ${trimmedBy === "size" || limit >= MEMORY_SEARCH_MAX_LIMIT ? "Narrow the query, dates or kind" : `Raise limit (at most ${MEMORY_SEARCH_MAX_LIMIT}) or narrow the query, dates or kind`} to see them.`,
    );
  } else if (atLeast) {
    lines.push("", `Only the first ${MEMORY_SEARCH_CANDIDATES} candidates were checked; narrow the query, dates or kind to be sure nothing is missed.`);
  }
  if (windowFull) {
    lines.push("", "This search reached the index's search window (the newest 5,000 matching chunks); older ones were not searched. Narrow the dates or kind to reach them.");
  }
  // Manual recall is logged as such (#36), with what was shown. Fail-open.
  logRecallUsage("manual", query || `(newest first${filterLine ? `: ${filterLine}` : ""})`, matched.slice(0, shown).map((entry) => entry.hit), new Set());
  return textResult(lines.join("\n"), {
    ...details,
    provider: provider.id,
    hits: matched.length,
    shown,
    leftOut,
    leftOutAtLeast: atLeast,
    trimmedBy,
    windowFull,
    hitIds: matched.slice(0, shown).map((entry) => entry.hit.chunkId),
  });
}

function documentMatchesId(document: MemoryDocument, id: string): boolean {
  const normalized = id.trim();
  if (!normalized) return false;
  const relativePath = typeof document.metadata?.relativePath === "string" ? document.metadata.relativePath : undefined;
  return [document.id, document.path, relativePath, document.title]
    .filter((value): value is string => Boolean(value))
    .some((value) => value === normalized || value.endsWith(`/${normalized}`));
}

/** One read, as the tool runs it: only a document the caller lists, never an arbitrary path. */
export function runMemoryRead(idValue: unknown, options: Pick<MemoryToolsOptions, "documents">): MemoryToolResult {
  const id = typeof idValue === "string" ? idValue.trim() : "";
  if (!id) return textResult("id is required", { error: "missing_id" });
  const documents = options.documents();
  const document = documents.find((candidate) => documentMatchesId(candidate, id));
  if (!document) {
    return textResult(`No MindStone memory document matched '${id}'. Search memory first, then read by id or runtime-relative path.`, { found: false, id, documents: documents.length });
  }
  const relativePath = typeof document.metadata?.relativePath === "string" ? document.metadata.relativePath : undefined;
  return textResult(
    [
      `MindStone memory document: ${redactSecrets(document.title ?? document.id)}`,
      `ID: ${document.id}`,
      relativePath ? `Path: ${relativePath}` : document.path ? `Path: ${document.path}` : undefined,
      `Kind: ${document.kind}`,
      "",
      redactSecrets(document.text.trim()),
    ].filter((line): line is string => line !== undefined).join("\n"),
    { found: true, id: document.id, title: document.title, path: document.path, relativePath, kind: document.kind, chars: document.text.length },
  );
}

/** The two tools, over the memory the caller gives them. */
export function createMemoryTools(options: MemoryToolsOptions): MemoryToolDefinition[] {
  const timeZone = options.timeZone ?? memorySearchTimeZone();
  return [
    {
      name: MEMORY_SEARCH_TOOL_NAME,
      label: "MindStone Memory Search",
      description: [
        "Search MindStone-Agent memory: memory files, journals and past conversations. Read-only.",
        `Filter by kind (memory, journal, conversation; lesson has no records here) and by date with since/until: ISO dates or ${RELATIVE_PHRASES}, resolved in the ${timeZone} time zone (weeks start Monday).`,
        "Leave out query and give since/until to list what was said in that period, newest first.",
        `Each result has its date and, for a conversation, the conversation's id (no titles are stored). Shows ${MEMORY_SEARCH_DEFAULT_LIMIT} results by default, at most ${MEMORY_SEARCH_MAX_LIMIT}, and says how many were left out.`,
      ].join(" "),
      promptSnippet: "Search MindStone-Agent memory, journals and past conversations, by topic and by date",
      promptGuidelines: [
        "Use mindstone_memory_search when prior MindStone context may help answer the current request, or when asked about earlier conversations.",
        "For questions like \"what did we talk about last week\", call mindstone_memory_search with kind conversation and since/until set to the period, and no query.",
      ],
      parameters: MEMORY_SEARCH_PARAMETERS_SCHEMA,
      execute: async (_toolCallId, params) => runMemorySearch(params, { ...options, timeZone }),
    },
    {
      name: MEMORY_READ_TOOL_NAME,
      label: "MindStone Memory Read",
      description: "Read a discovered MindStone-Agent memory document by id, title, absolute path, or runtime-relative path. Does not read arbitrary filesystem paths.",
      promptSnippet: "Read a discovered MindStone-Agent memory document by id or runtime-relative path",
      promptGuidelines: ["Use mindstone_memory_read after mindstone_memory_search when more exact memory detail is needed."],
      parameters: MEMORY_READ_PARAMETERS_SCHEMA,
      execute: async (_toolCallId, params) => runMemoryRead(params.id, options),
    },
  ];
}
