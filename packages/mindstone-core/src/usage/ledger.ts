/**
 * The usage ledger (#323): one row per model call, appended to `<dataDir>/usage/usage.sqlite`.
 *
 * Counts and metadata only. The table has no column that could hold a prompt, a reply, a tool's
 * arguments or result, or an error's text; and every id written to it (user, conversation, session
 * key, agent, persona, run) is checked: one that doesn't look like an id (whitespace, also once
 * URL-decoded, a control character, or longer than USAGE_MAX_ID_CHARS) is stored as a hash of
 * itself, so a client that puts words where an id goes (an OpenAI `user` field, a conversation
 * header) can't get them into the ledger. Rows are only appended, and deleted only by retention.
 *
 * Reads are for the admin API: a summary grouped by day, user, agent, model, purpose or
 * conversation, a conversation's turns with their tool rounds and delegated children, the rows
 * themselves for CSV, and the models seen with whether each is priced. Costs are worked out on read
 * from the price table (prices.ts).
 */
import { createHash } from "node:crypto";
import { mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { DatabaseSync, type SQLInputValue } from "node:sqlite";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import type { ModelUsageRow, UsagePurpose } from "./attribution.js";
import { usageCost, type UsagePrice } from "./prices.js";

export const USAGE_MAX_ID_CHARS = 128;
const SCHEMA_VERSION = 1;

export function usageLedgerPath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(paths.dataDir, "usage", "usage.sqlite");
}

/**
 * An id as the ledger stores it: as given when it looks like an id, else `h:` and a hash of it. The
 * same value always gives the same stored id, so filters and grouping still work; a filter value
 * goes through this too.
 */
export function usageLedgerId(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (!trimmed) return null;
  let decoded = trimmed;
  try {
    decoded = decodeURIComponent(trimmed);
  } catch {
    decoded = trimmed;
  }
  const looksLikeId = trimmed.length <= USAGE_MAX_ID_CHARS && !/[\s\u0000-\u001f\u007f]/.test(trimmed) && !/[\s\u0000-\u001f\u007f]/.test(decoded);
  return looksLikeId ? trimmed : `h:${createHash("sha256").update(trimmed).digest("hex").slice(0, 32)}`;
}

/** A short label (provider, model, deployment, purpose, stop reason, tool name), or null. */
function usageLabel(value: unknown, max = 200): string | null {
  return typeof value === "string" && value.length > 0 && value.length <= max && /^[^\s\u0000-\u001f\u007f"'`<>\\]+$/.test(value) ? value : null;
}

export type UsageFilter = {
  /** Inclusive, ISO date or time. */
  from?: string;
  /** Exclusive, ISO date or time (a bare date means the end of that day). */
  to?: string;
  userId?: string;
  agentId?: string;
  /** provider/model, as the price table names it. */
  model?: string;
  purpose?: string;
  conversationId?: string;
};

export const USAGE_GROUP_BY = ["day", "user", "agent", "model", "purpose", "conversation"] as const;
export type UsageGroupBy = (typeof USAGE_GROUP_BY)[number];

export type UsageTotals = {
  calls: number;
  inputTokens: number;
  outputTokens: number;
  cachedTokens: number;
  cacheWriteTokens: number;
  reasoningTokens: number;
  totalTokens: number;
  estimatedCalls: number;
  /** Metered cost in USD of the priced calls; null when no call here is priced. */
  cost: number | null;
  /** Would-be cost in USD of calls to models priced as a reference (subscription or local); null when none. */
  referenceCost: number | null;
  unpricedCalls: number;
  /** "priced": every call has a price; "partial": some do; "unpriced": none do; "none": no calls. */
  pricing: "priced" | "partial" | "unpriced" | "none";
};

export type UsageCall = {
  id: number;
  at: string;
  userId: string | null;
  audience: string | null;
  agentId: string | null;
  personaId: string | null;
  conversationId: string | null;
  sessionKey: string | null;
  runId: string | null;
  parentRunId: string | null;
  provider: string;
  model: string;
  deployment: string | null;
  purpose: string;
  inputTokens: number;
  outputTokens: number;
  cachedTokens: number;
  cacheWriteTokens: number;
  reasoningTokens: number;
  totalTokens: number;
  estimated: boolean;
  toolNames: string[];
  stopReason: string | null;
  durationMs: number | null;
  cost: number | null;
  referenceCost: number | null;
  pricing: "priced" | "reference" | "unpriced";
};

type Row = Record<string, SQLInputValue>;

function isoBound(value: string | undefined, end: boolean): string | undefined {
  if (!value) return undefined;
  if (/^\d{4}-\d{2}-\d{2}$/.test(value)) {
    const day = new Date(`${value}T00:00:00.000Z`);
    if (Number.isNaN(day.getTime())) throw new UsageQueryError(`not a date: ${value}`);
    if (end) day.setUTCDate(day.getUTCDate() + 1);
    return day.toISOString();
  }
  const parsed = new Date(value);
  if (Number.isNaN(parsed.getTime())) throw new UsageQueryError(`not a date or time: ${value.slice(0, 40)}`);
  return parsed.toISOString();
}

/** A query the ledger refuses (a bad date, cursor or group): the admin API answers 400. */
export class UsageQueryError extends Error {}

function where(filter: UsageFilter): { sql: string; params: SQLInputValue[] } {
  const clauses: string[] = [];
  const params: SQLInputValue[] = [];
  const from = isoBound(filter.from, false);
  const to = isoBound(filter.to, true);
  if (from) { clauses.push("at >= ?"); params.push(from); }
  if (to) { clauses.push("at < ?"); params.push(to); }
  const eq = (column: string, value: string | undefined, stored: (v: string) => string | null) => {
    if (value === undefined) return;
    clauses.push(`${column} = ?`);
    params.push(stored(value) ?? "\u0000none");
  };
  eq("user_id", filter.userId, usageLedgerId);
  eq("agent_id", filter.agentId, usageLedgerId);
  eq("conversation_id", filter.conversationId, usageLedgerId);
  eq("purpose", filter.purpose, (v) => usageLabel(v));
  if (filter.model !== undefined) {
    clauses.push("(provider || '/' || model) = ?");
    params.push(filter.model);
  }
  return { sql: clauses.length ? `WHERE ${clauses.join(" AND ")}` : "", params };
}

const GROUP_COLUMN: Record<UsageGroupBy, string> = {
  day: "substr(at, 1, 10)",
  user: "user_id",
  agent: "agent_id",
  model: "(provider || '/' || model)",
  purpose: "purpose",
  conversation: "conversation_id",
};

function emptyTotals(): UsageTotals {
  return { calls: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0, totalTokens: 0, estimatedCalls: 0, cost: null, referenceCost: null, unpricedCalls: 0, pricing: "none" };
}

type Counts = { calls: number; inputTokens: number; outputTokens: number; cachedTokens: number; cacheWriteTokens: number; reasoningTokens: number; estimatedCalls: number };

/** Adds `counts` of one model's calls into `totals`, pricing them at `price`. */
function addInto(totals: UsageTotals, counts: Counts, price: UsagePrice | undefined): void {
  totals.calls += counts.calls;
  totals.inputTokens += counts.inputTokens;
  totals.outputTokens += counts.outputTokens;
  totals.cachedTokens += counts.cachedTokens;
  totals.cacheWriteTokens += counts.cacheWriteTokens;
  totals.reasoningTokens += counts.reasoningTokens;
  totals.totalTokens += counts.inputTokens + counts.outputTokens + counts.cachedTokens + counts.cacheWriteTokens;
  totals.estimatedCalls += counts.estimatedCalls;
  if (!price) totals.unpricedCalls += counts.calls;
  else if (price.referencePrice) totals.referenceCost = (totals.referenceCost ?? 0) + usageCost(counts, price);
  else totals.cost = (totals.cost ?? 0) + usageCost(counts, price);
}

function settle<T extends UsageTotals>(totals: T): T {
  totals.pricing = totals.calls === 0 ? "none" : totals.unpricedCalls === 0 ? "priced" : totals.unpricedCalls === totals.calls ? "unpriced" : "partial";
  if (totals.cost !== null) totals.cost = Math.round(totals.cost * 1e8) / 1e8;
  if (totals.referenceCost !== null) totals.referenceCost = Math.round(totals.referenceCost * 1e8) / 1e8;
  return totals;
}

function encodeCursor(value: Record<string, number>): string {
  return Buffer.from(JSON.stringify(value)).toString("base64url");
}

function decodeCursor(cursor: string | undefined, key: string): number | undefined {
  if (cursor === undefined) return undefined;
  try {
    if (!/^[A-Za-z0-9_-]{1,200}$/.test(cursor)) throw new Error("bad");
    const value = (JSON.parse(Buffer.from(cursor, "base64url").toString("utf8")) as Record<string, unknown>)[key];
    if (typeof value !== "number" || !Number.isInteger(value) || value < 0) throw new Error("bad");
    return value;
  } catch {
    throw new UsageQueryError("not a cursor this report gave");
  }
}

export type UsageGroup = UsageTotals & { key: string | null };

export class UsageLedger {
  readonly path: string;
  readonly #db: DatabaseSync;
  readonly #insert: ReturnType<DatabaseSync["prepare"]>;

  constructor(path: string) {
    this.path = path;
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    this.#db = new DatabaseSync(path);
    // Writes happen on the gateway's own thread, after each model call: wait briefly, never long.
    this.#db.exec("PRAGMA busy_timeout = 500");
    this.#db.exec("PRAGMA journal_mode = WAL");
    this.#db.exec(`CREATE TABLE IF NOT EXISTS usage_calls (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      at TEXT NOT NULL,
      user_id TEXT,
      audience TEXT,
      agent_id TEXT,
      persona_id TEXT,
      conversation_id TEXT,
      session_key TEXT,
      run_id TEXT,
      parent_run_id TEXT,
      provider TEXT NOT NULL,
      model TEXT NOT NULL,
      deployment TEXT,
      purpose TEXT NOT NULL,
      input_tokens INTEGER NOT NULL DEFAULT 0,
      output_tokens INTEGER NOT NULL DEFAULT 0,
      cached_tokens INTEGER NOT NULL DEFAULT 0,
      cache_write_tokens INTEGER NOT NULL DEFAULT 0,
      reasoning_tokens INTEGER NOT NULL DEFAULT 0,
      estimated INTEGER NOT NULL DEFAULT 0,
      tool_names TEXT,
      stop_reason TEXT,
      duration_ms INTEGER
    )`);
    this.#db.exec("CREATE INDEX IF NOT EXISTS usage_calls_at ON usage_calls (at)");
    this.#db.exec("CREATE INDEX IF NOT EXISTS usage_calls_user_at ON usage_calls (user_id, at)");
    this.#db.exec("CREATE INDEX IF NOT EXISTS usage_calls_conversation ON usage_calls (conversation_id, at)");
    this.#db.exec("CREATE INDEX IF NOT EXISTS usage_calls_run ON usage_calls (run_id)");
    this.#db.exec(`PRAGMA user_version = ${SCHEMA_VERSION}`);
    this.#insert = this.#db.prepare(`INSERT INTO usage_calls (at, user_id, audience, agent_id, persona_id, conversation_id, session_key, run_id, parent_run_id,
      provider, model, deployment, purpose, input_tokens, output_tokens, cached_tokens, cache_write_tokens, reasoning_tokens, estimated, tool_names, stop_reason, duration_ms)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`);
  }

  close(): void {
    this.#db.close();
  }

  /** Appends one row. Only the ledger's own columns are read from it, each checked. */
  append(row: ModelUsageRow): void {
    const n = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? Math.round(value) : 0);
    const tools = Array.isArray(row.toolNames) ? row.toolNames.map((name) => usageLabel(name, 64)).filter((name): name is string => Boolean(name)).slice(0, 32) : [];
    const at = typeof row.at === "string" && !Number.isNaN(Date.parse(row.at)) ? new Date(row.at).toISOString() : new Date().toISOString();
    this.#insert.run(
      at,
      usageLedgerId(row.userId),
      usageLabel(row.audience, 16),
      usageLedgerId(row.agentId),
      usageLedgerId(row.personaId),
      usageLedgerId(row.conversationId),
      usageLedgerId(row.sessionKey),
      usageLedgerId(row.runId),
      usageLedgerId(row.parentRunId),
      usageLabel(row.provider) ?? "unknown",
      usageLabel(row.model) ?? "unknown",
      usageLabel(row.deployment),
      usageLabel(row.purpose, 32) ?? "chat_reply",
      n(row.inputTokens),
      n(row.outputTokens),
      n(row.cachedTokens),
      n(row.cacheWriteTokens),
      n(row.reasoningTokens),
      row.estimated === true ? 1 : 0,
      tools.length ? JSON.stringify(tools) : null,
      usageLabel(row.stopReason, 32),
      typeof row.durationMs === "number" && Number.isFinite(row.durationMs) ? Math.max(0, Math.round(row.durationMs)) : null,
    );
  }

  /** Deletes rows older than `days`; returns how many. */
  prune(days: number, now = Date.now()): number {
    const cutoff = new Date(now - days * 86_400_000).toISOString();
    return Number(this.#db.prepare("DELETE FROM usage_calls WHERE at < ?").run(cutoff).changes);
  }

  /** Totals for the filter, and with `groupBy` one group per key, paged. */
  summary(input: {
    filter: UsageFilter;
    prices: Map<string, UsagePrice>;
    groupBy?: UsageGroupBy;
    /** "cost" (default for every group but day), "tokens", or "key" (default for day: newest first). */
    sort?: "cost" | "tokens" | "key";
    limit?: number;
    cursor?: string;
  }): { totals: UsageTotals; groups?: UsageGroup[]; next?: string } {
    const { sql, params } = where(input.filter);
    const sums = `COUNT(*) AS calls, SUM(input_tokens) AS input, SUM(output_tokens) AS output, SUM(cached_tokens) AS cached,
      SUM(cache_write_tokens) AS cache_write, SUM(reasoning_tokens) AS reasoning, SUM(estimated) AS estimated`;
    const counts = (row: Row): Counts => ({
      calls: Number(row.calls ?? 0), inputTokens: Number(row.input ?? 0), outputTokens: Number(row.output ?? 0), cachedTokens: Number(row.cached ?? 0),
      cacheWriteTokens: Number(row.cache_write ?? 0), reasoningTokens: Number(row.reasoning ?? 0), estimatedCalls: Number(row.estimated ?? 0),
    });
    const totals = emptyTotals();
    const byModel = this.#db.prepare(`SELECT (provider || '/' || model) AS model_key, ${sums} FROM usage_calls ${sql} GROUP BY model_key`).all(...params) as Row[];
    for (const row of byModel) addInto(totals, counts(row), input.prices.get(String(row.model_key)));
    settle(totals);
    if (!input.groupBy) return { totals };
    const column = GROUP_COLUMN[input.groupBy];
    if (!column) throw new UsageQueryError("not a grouping");
    const rows = this.#db.prepare(`SELECT ${column} AS group_key, (provider || '/' || model) AS model_key, ${sums} FROM usage_calls ${sql} GROUP BY group_key, model_key`).all(...params) as Row[];
    const groups = new Map<string, UsageGroup>();
    for (const row of rows) {
      const key = row.group_key === null ? null : String(row.group_key);
      const mapKey = key ?? "\u0000";
      let group = groups.get(mapKey);
      if (!group) {
        group = { key, ...emptyTotals() };
        groups.set(mapKey, group);
      }
      addInto(group, counts(row), input.prices.get(String(row.model_key)));
    }
    const sort = input.sort ?? (input.groupBy === "day" ? "key" : "cost");
    const list = [...groups.values()].map(settle);
    const byKey = (a: UsageGroup, b: UsageGroup) => (a.key ?? "").localeCompare(b.key ?? "");
    list.sort((a, b) => {
      if (sort === "key") return input.groupBy === "day" ? -byKey(a, b) : byKey(a, b);
      if (sort === "cost") {
        const ca = (a.cost ?? -1) + (a.referenceCost ?? 0);
        const cb = (b.cost ?? -1) + (b.referenceCost ?? 0);
        if (cb !== ca) return cb - ca;
      }
      return b.totalTokens - a.totalTokens || byKey(a, b);
    });
    const limit = Math.min(Math.max(1, Math.floor(input.limit ?? 50)), 500);
    const offset = decodeCursor(input.cursor, "o") ?? 0;
    const page = list.slice(offset, offset + limit);
    return { totals, groups: page, ...(offset + limit < list.length ? { next: encodeCursor({ o: offset + limit }) } : {}) };
  }

  /** The rows for the filter, oldest first, paged by id. */
  calls(input: { filter: UsageFilter; prices: Map<string, UsagePrice>; limit?: number; cursor?: string }): { calls: UsageCall[]; next?: string } {
    const { sql, params } = where(input.filter);
    const after = decodeCursor(input.cursor, "id") ?? 0;
    const limit = Math.min(Math.max(1, Math.floor(input.limit ?? 500)), 5000);
    const clause = sql ? `${sql} AND id > ?` : "WHERE id > ?";
    const rows = this.#db.prepare(`SELECT * FROM usage_calls ${clause} ORDER BY id LIMIT ?`).all(...params, after, limit + 1) as Row[];
    const calls = rows.slice(0, limit).map((row) => toCall(row, input.prices));
    return { calls, ...(rows.length > limit ? { next: encodeCursor({ id: calls.at(-1)!.id }) } : {}) };
  }

  /** Every row of one conversation (within the filter), oldest first. */
  conversationCalls(conversationId: string, filter: UsageFilter, prices: Map<string, UsagePrice>, max = 20_000): UsageCall[] {
    const { sql, params } = where({ ...filter, conversationId });
    const rows = this.#db.prepare(`SELECT * FROM usage_calls ${sql} ORDER BY id LIMIT ?`).all(...params, max) as Row[];
    return rows.map((row) => toCall(row, prices));
  }

  /** The models seen (within the filter), with their calls and whether each is priced. */
  models(filter: UsageFilter, prices: Map<string, UsagePrice>): Array<{ model: string; provider: string; calls: number; lastAt: string; price: UsagePrice | null; pricing: "priced" | "reference" | "unpriced" }> {
    const { sql, params } = where(filter);
    const rows = this.#db.prepare(`SELECT provider, (provider || '/' || model) AS model_key, COUNT(*) AS calls, MAX(at) AS last_at FROM usage_calls ${sql} GROUP BY model_key ORDER BY calls DESC`).all(...params) as Row[];
    return rows.map((row) => {
      const price = prices.get(String(row.model_key)) ?? null;
      return { model: String(row.model_key), provider: String(row.provider), calls: Number(row.calls), lastAt: String(row.last_at), price, pricing: !price ? "unpriced" : price.referencePrice ? "reference" : "priced" };
    });
  }
}

function toCall(row: Row, prices: Map<string, UsagePrice>): UsageCall {
  const str = (value: SQLInputValue) => (value === null || value === undefined ? null : String(value));
  const counts = {
    inputTokens: Number(row.input_tokens ?? 0),
    outputTokens: Number(row.output_tokens ?? 0),
    cachedTokens: Number(row.cached_tokens ?? 0),
    cacheWriteTokens: Number(row.cache_write_tokens ?? 0),
    reasoningTokens: Number(row.reasoning_tokens ?? 0),
  };
  const price = prices.get(`${row.provider}/${row.model}`);
  const cost = price ? Math.round(usageCost(counts, price) * 1e8) / 1e8 : null;
  let toolNames: string[] = [];
  try {
    const parsed = row.tool_names ? JSON.parse(String(row.tool_names)) : [];
    toolNames = Array.isArray(parsed) ? parsed.filter((name): name is string => typeof name === "string") : [];
  } catch {
    toolNames = [];
  }
  return {
    id: Number(row.id),
    at: String(row.at),
    userId: str(row.user_id),
    audience: str(row.audience),
    agentId: str(row.agent_id),
    personaId: str(row.persona_id),
    conversationId: str(row.conversation_id),
    sessionKey: str(row.session_key),
    runId: str(row.run_id),
    parentRunId: str(row.parent_run_id),
    provider: String(row.provider),
    model: `${row.provider}/${row.model}`,
    deployment: str(row.deployment),
    purpose: String(row.purpose) as UsagePurpose,
    ...counts,
    totalTokens: counts.inputTokens + counts.outputTokens + counts.cachedTokens + counts.cacheWriteTokens,
    estimated: Number(row.estimated) === 1,
    toolNames,
    stopReason: str(row.stop_reason),
    durationMs: row.duration_ms === null || row.duration_ms === undefined ? null : Number(row.duration_ms),
    cost: price && !price.referencePrice ? cost : null,
    referenceCost: price?.referencePrice ? cost : null,
    pricing: !price ? "unpriced" : price.referencePrice ? "reference" : "priced",
  };
}

/** Totals over calls already read (a turn, a child, a conversation). */
export function usageTotalsOf(calls: UsageCall[], prices: Map<string, UsagePrice>): UsageTotals {
  const totals = emptyTotals();
  for (const call of calls) {
    addInto(totals, {
      calls: 1, inputTokens: call.inputTokens, outputTokens: call.outputTokens, cachedTokens: call.cachedTokens,
      cacheWriteTokens: call.cacheWriteTokens, reasoningTokens: call.reasoningTokens, estimatedCalls: call.estimated ? 1 : 0,
    }, prices.get(call.model));
  }
  return settle(totals);
}

export type UsageConversationTurn = {
  runId: string;
  at: string;
  agentId: string | null;
  personaId: string | null;
  userId: string | null;
  totals: UsageTotals;
  /** This turn's own calls: its replies and tool rounds, and what ran for it (recall, compaction, vision, the memory decision). */
  calls: UsageCall[];
  /** Delegated children, each with its own calls. */
  children: Array<{ runId: string; at: string; agentId: string | null; totals: UsageTotals; calls: UsageCall[] }>;
};

/** A conversation's calls arranged as turns, each with its tool rounds and children; calls with no turn (titles, summaries) apart. */
export function usageConversationDetail(calls: UsageCall[], prices: Map<string, UsagePrice>): { totals: UsageTotals; turns: UsageConversationTurn[]; other: UsageCall[] } {
  const turns = new Map<string, UsageConversationTurn>();
  const childCalls = new Map<string, Map<string, UsageCall[]>>();
  const other: UsageCall[] = [];
  for (const call of calls) {
    if (call.parentRunId) {
      const byChild = childCalls.get(call.parentRunId) ?? new Map<string, UsageCall[]>();
      childCalls.set(call.parentRunId, byChild);
      const childId = call.runId ?? "unknown";
      byChild.set(childId, [...(byChild.get(childId) ?? []), call]);
      continue;
    }
    if (!call.runId) {
      other.push(call);
      continue;
    }
    let turn = turns.get(call.runId);
    if (!turn) {
      turn = { runId: call.runId, at: call.at, agentId: call.agentId, personaId: call.personaId, userId: call.userId, totals: emptyTotals(), calls: [], children: [] };
      turns.set(call.runId, turn);
    }
    if (!turn.personaId && call.personaId) turn.personaId = call.personaId;
    turn.calls.push(call);
  }
  for (const [parentRunId, byChild] of childCalls) {
    let turn = turns.get(parentRunId);
    if (!turn) {
      // The parent's own calls are outside the filter (or it made none): its children still show.
      const first = [...byChild.values()][0]![0]!;
      turn = { runId: parentRunId, at: first.at, agentId: null, personaId: null, userId: first.userId, totals: emptyTotals(), calls: [], children: [] };
      turns.set(parentRunId, turn);
    }
    for (const [runId, list] of byChild) turn.children.push({ runId, at: list[0]!.at, agentId: list[0]!.agentId, totals: usageTotalsOf(list, prices), calls: list });
  }
  const ordered = [...turns.values()].sort((a, b) => a.at.localeCompare(b.at));
  for (const turn of ordered) turn.totals = usageTotalsOf([...turn.calls, ...turn.children.flatMap((child) => child.calls)], prices);
  return { totals: usageTotalsOf(calls, prices), turns: ordered, other };
}

const CSV_COLUMNS: Array<[string, (call: UsageCall) => unknown]> = [
  ["id", (c) => c.id], ["at", (c) => c.at], ["user", (c) => c.userId], ["audience", (c) => c.audience], ["agent", (c) => c.agentId],
  ["persona", (c) => c.personaId], ["conversation", (c) => c.conversationId], ["run", (c) => c.runId], ["parent_run", (c) => c.parentRunId],
  ["provider", (c) => c.provider], ["model", (c) => c.model], ["deployment", (c) => c.deployment], ["purpose", (c) => c.purpose],
  ["input_tokens", (c) => c.inputTokens], ["output_tokens", (c) => c.outputTokens], ["cached_tokens", (c) => c.cachedTokens],
  ["cache_write_tokens", (c) => c.cacheWriteTokens], ["reasoning_tokens", (c) => c.reasoningTokens], ["total_tokens", (c) => c.totalTokens],
  ["estimated", (c) => (c.estimated ? "true" : "false")], ["tools", (c) => c.toolNames.join(" ")], ["stop_reason", (c) => c.stopReason],
  ["duration_ms", (c) => c.durationMs], ["cost_usd", (c) => c.cost], ["reference_cost_usd", (c) => c.referenceCost], ["pricing", (c) => c.pricing],
];

const GROUP_CSV_COLUMNS: Array<[string, (group: UsageGroup) => unknown]> = [
  ["key", (g) => g.key], ["calls", (g) => g.calls], ["input_tokens", (g) => g.inputTokens], ["output_tokens", (g) => g.outputTokens],
  ["cached_tokens", (g) => g.cachedTokens], ["cache_write_tokens", (g) => g.cacheWriteTokens], ["reasoning_tokens", (g) => g.reasoningTokens],
  ["total_tokens", (g) => g.totalTokens], ["estimated_calls", (g) => g.estimatedCalls], ["cost_usd", (g) => g.cost],
  ["reference_cost_usd", (g) => g.referenceCost], ["unpriced_calls", (g) => g.unpricedCalls], ["pricing", (g) => g.pricing],
];

/** One CSV field: quoted when needed, and a leading = + - @ neutralised so a spreadsheet doesn't run it. */
export function usageCsvField(value: unknown): string {
  if (value === null || value === undefined) return "";
  let text = String(value);
  if (typeof value === "string" && /^[=+\-@\t\r]/.test(text)) text = `'${text}`;
  return /[",\r\n]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
}

export function usageCsvHeader(columns: Array<string> = CSV_COLUMNS.map(([name]) => name)): string {
  return `${columns.join(",")}\r\n`;
}

/** Rows as CSV lines; `omit` names columns left out (a non-admin's export has no persona or session). */
export function usageCallsCsv(calls: UsageCall[], omit: string[] = []): { header: string; lines: string } {
  const columns = CSV_COLUMNS.filter(([name]) => !omit.includes(name));
  return {
    header: usageCsvHeader(columns.map(([name]) => name)),
    lines: calls.map((call) => `${columns.map(([, get]) => usageCsvField(get(call))).join(",")}\r\n`).join(""),
  };
}

export function usageGroupsCsv(groups: UsageGroup[]): string {
  return usageCsvHeader(GROUP_CSV_COLUMNS.map(([name]) => name)) + groups.map((group) => `${GROUP_CSV_COLUMNS.map(([, get]) => usageCsvField(get(group))).join(",")}\r\n`).join("");
}
