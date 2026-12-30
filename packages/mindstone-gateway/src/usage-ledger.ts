/**
 * The gateway's side of the usage ledger (#323): the sink every model call reports to, and the
 * helper the Pi call sites use. The ledger itself (SQLite, append-only, counts and metadata only)
 * and the attribution carried with each call are core's (`@mindstone-agent/core` usage/).
 */
import type { ServerResponse } from "node:http";
import {
  USAGE_GROUP_BY,
  UsageQueryError,
  isUsagePurpose,
  usageCallsCsv,
  usageConversationDetail,
  usageGroupsCsv,
  usagePriceTable,
  priceTableForDisplay,
  estimateUsageTokens,
  piModelDeployment,
  recordModelUsage,
  runtimePathsFromEnv,
  setModelUsageSink,
  usageFromPiMessage,
  usageLedgerPath,
  usageRetentionDays,
  UsageLedger,
  type MindStoneConfig,
  type UsageCall,
  type UsageFilter,
  type UsageGroupBy,
  type UsagePurpose,
} from "@mindstone-agent/core";
import { renderDocx, renderPdf } from "./report-document.js";
import { USAGE_REPORT_VIEWS, buildUsageReport, type UsageReportView } from "./usage-report.js";

function replyText(message: unknown): string {
  const content = message && typeof message === "object" ? (message as { content?: unknown }).content : undefined;
  if (!Array.isArray(content)) return "";
  return content.map((part) => ((part as { type?: unknown } | null)?.type === "text" && typeof (part as { text?: unknown }).text === "string" ? (part as { text: string }).text : "")).join("");
}

/** A tool call to a name the turn doesn't offer: the name is the model's own text, so it isn't kept. */
export const UNKNOWN_TOOL_NAME = "unknown_tool";

/**
 * The names of the tools an assistant message called (names only, never arguments). A name not in
 * `knownTools` (the tools the turn offered) is recorded as unknown_tool: a model can call any name,
 * and a made-up one is text it wrote. No set given: the turn offered no tools.
 */
export function toolNamesOfAssistantMessage(message: unknown, knownTools?: ReadonlySet<string>): string[] {
  const content = message && typeof message === "object" ? (message as { content?: unknown }).content : undefined;
  if (!Array.isArray(content)) return [];
  return content
    .filter((block) => (block as { type?: unknown } | null)?.type === "toolCall")
    .map((block) => (block as { name?: unknown }).name)
    .map((name) => (typeof name === "string" && knownTools?.has(name) ? name : UNKNOWN_TOOL_NAME));
}

/**
 * Reports one Pi model call: the provider's counts, else (for a call that finished) an estimate from
 * the texts sent and the reply, marked estimated. A call that failed or was stopped with no counts
 * is recorded with none. Only counts are reported, never the texts.
 */
export function recordPiModelCall(
  model: { provider: string; id: string; api?: string },
  assistant: unknown,
  purpose: UsagePurpose,
  input: { sent?: string[]; startedAt?: number; knownTools?: ReadonlySet<string> } = {},
): void {
  const stopReason = (assistant as { stopReason?: unknown } | undefined)?.stopReason;
  const counts = usageFromPiMessage(assistant);
  const brokeOff = stopReason === "error" || stopReason === "aborted";
  // A call that broke off with no counts (Pi's stand-in message for a request that failed, often before
  // it reached the provider) is not a billed call: nothing is recorded (#323 review).
  if (brokeOff && !counts) return;
  recordModelUsage({
    provider: model.provider,
    model: model.id,
    deployment: piModelDeployment(model),
    ...(counts ?? (brokeOff ? {} : { inputTokens: estimateUsageTokens(...(input.sent ?? [])), outputTokens: estimateUsageTokens(replyText(assistant)) })),
    estimated: !counts && !brokeOff,
    toolNames: toolNamesOfAssistantMessage(assistant, input.knownTools),
    stopReason: typeof stopReason === "string" ? stopReason : undefined,
    durationMs: input.startedAt === undefined ? undefined : Date.now() - input.startedAt,
  }, purpose);
}

let ledger: UsageLedger | undefined;
let ledgerFailedAt = 0;
let lastPruneAt = 0;
const PRUNE_EVERY_MS = 60 * 60 * 1000;

/** The gateway's open ledger (opened on first use), or undefined when it can't be opened. */
export function gatewayUsageLedger(): UsageLedger | undefined {
  if (ledger) return ledger;
  // After a failure, tried again a minute later, not on every model call.
  if (ledgerFailedAt && Date.now() - ledgerFailedAt < 60_000) return undefined;
  try {
    ledger = new UsageLedger(usageLedgerPath(runtimePathsFromEnv()));
    ledgerFailedAt = 0;
  } catch (error) {
    ledgerFailedAt = Date.now();
    console.warn(`[mindstone] the usage ledger could not be opened; model calls are not counted: ${error instanceof Error ? error.message : String(error)}`);
    ledger = undefined;
  }
  return ledger;
}

/** Applies usage.retentionDays at most once an hour (or now, with `force`). */
export function pruneUsageLedger(config: MindStoneConfig | undefined, force = false): number {
  const days = usageRetentionDays(config?.usage);
  if (days === undefined) return 0;
  if (!force && Date.now() - lastPruneAt < PRUNE_EVERY_MS) return 0;
  lastPruneAt = Date.now();
  try {
    return gatewayUsageLedger()?.prune(days) ?? 0;
  } catch (error) {
    console.warn(`[mindstone] the usage ledger could not be pruned: ${error instanceof Error ? error.message : String(error)}`);
    return 0;
  }
}

/** Starts counting: every model call in this process is appended to the ledger. */
export function startUsageLedger(loadConfig: () => MindStoneConfig | undefined): void {
  setModelUsageSink((row) => {
    const opened = gatewayUsageLedger();
    if (!opened) return;
    opened.append(row);
    if (Date.now() - lastPruneAt >= PRUNE_EVERY_MS) pruneUsageLedger(loadConfig());
  });
  pruneUsageLedger(loadConfig(), true);
}

/** A compaction's model calls (Pi reports their usage on the result): one compaction row. */
export function recordPiCompactionUsage(result: unknown, model: { provider: string; id: string; api?: string }): void {
  const usage = result && typeof result === "object" ? (result as { usage?: unknown }).usage : undefined;
  if (!usage) return;
  recordPiModelCall(model, { usage, stopReason: "stop" }, "compaction");
}

/**
 * One Pi session event: an assistant message that ended is one model call (a tool round when it
 * called a tool, else the reply); a compaction that ended carries its own calls' usage.
 */
export function recordPiSessionUsageEvent(
  event: { type?: string; message?: unknown; result?: unknown; aborted?: boolean },
  sessionModel: { provider: string; id: string; api?: string },
  clock: { roundStartedAt: number; knownTools?: ReadonlySet<string> },
): void {
  try {
    const message = event.message as { role?: unknown; provider?: unknown; model?: unknown; api?: unknown } | undefined;
    if (event.type === "message_start" && message?.role === "assistant") {
      clock.roundStartedAt = Date.now();
      return;
    }
    if (event.type === "message_end" && message?.role === "assistant") {
      // The model that answered (a session can fall back from the one asked for).
      const model = typeof message.provider === "string" && typeof message.model === "string"
        ? { provider: message.provider, id: message.model, api: typeof message.api === "string" ? message.api : sessionModel.api }
        : sessionModel;
      recordPiModelCall(model, message, toolNamesOfAssistantMessage(message).length > 0 ? "tool_round" : "chat_reply", { startedAt: clock.roundStartedAt, knownTools: clock.knownTools });
      clock.roundStartedAt = Date.now();
      return;
    }
    if (event.type === "compaction_end" && !event.aborted) recordPiCompactionUsage(event.result, sessionModel);
  } catch {
    // Counting never breaks the turn.
  }
}

/**
 * Who a turn's calls count against when the caller didn't say: a Console user (the openai surface's
 * sender, `non-owner:` taken off), else `<channel>:<sender>` (a connector's or a REST caller's).
 */
export function usageUserFromSource(source: { substrate?: string; channel?: string; senderId?: string } | undefined): string | undefined {
  const sender = typeof source?.senderId === "string" && source.senderId.trim() ? source.senderId.trim() : undefined;
  if (!sender) return undefined;
  if (source?.substrate === "openai") return sender.startsWith("non-owner:") ? sender.slice("non-owner:".length) : sender;
  return `${source?.channel ?? source?.substrate ?? "unknown"}:${sender}`;
}

// ---------------------------------------------------------------------------
// The admin API's usage routes (#323).
// ---------------------------------------------------------------------------

/** Who is asking: an admin sees everyone's usage; anyone else only their own (Clint, 2026-12-05). */
export type UsageViewer = { admin: true; userId?: string } | { admin: false; userId: string };

const MAX_PARAM_CHARS = 256;
const CSV_MAX_ROWS = 100_000;

type Send = (res: ServerResponse, status: number, body: unknown, headers?: Record<string, string>) => void;

/** The filter a request asks for, with a non-admin's held to their own user (server side, whatever they ask). */
export function usageFilterForViewer(params: URLSearchParams, viewer: UsageViewer): { filter: UsageFilter } | { status: number; error: string } {
  const read = (name: string): string | undefined => {
    const value = params.get(name);
    return value === null || value.trim() === "" ? undefined : value.trim();
  };
  for (const name of ["from", "to", "user", "agent", "model", "purpose", "conversation"]) {
    if ((params.get(name)?.length ?? 0) > MAX_PARAM_CHARS) return { status: 400, error: `${name} is too long` };
  }
  const purpose = read("purpose");
  if (purpose !== undefined && !isUsagePurpose(purpose)) return { status: 400, error: "purpose is not one the ledger records" };
  const user = read("user");
  if (!viewer.admin && user !== undefined && user !== viewer.userId) return { status: 403, error: "you can see only your own usage" };
  return {
    filter: {
      from: read("from"),
      to: read("to"),
      // A non-admin is always held to their own rows, whether or not they named themselves.
      userId: viewer.admin ? user : viewer.userId,
      agentId: read("agent"),
      model: read("model"),
      purpose,
      conversationId: read("conversation"),
    },
  };
}

/**
 * A call as a viewer sees it: a non-admin doesn't see which persona answered or the session key (the
 * owner's routing, as a non-owner's chat reply doesn't show them, #105).
 */
export function usageCallForViewer(call: UsageCall, viewer: UsageViewer): Partial<UsageCall> {
  if (viewer.admin) return call;
  const { personaId: _persona, sessionKey: _session, ...rest } = call;
  return rest;
}

function parseLimit(value: string | null, max: number): number | undefined | false {
  if (value === null) return undefined;
  const n = Number(value);
  return Number.isInteger(n) && n >= 1 && n <= max ? n : false;
}

/**
 * GET /admin/usage/summary, /admin/usage/conversations/<id>, /admin/usage/export.csv, export.docx,
 * export.pdf and
 * /admin/usage/models. The caller has passed the admin credential; `viewer` says whether the
 * forwarded role is admin.
 */
export function handleUsageAdminRequest(input: {
  method: string | undefined;
  url: URL;
  res: ServerResponse;
  config: MindStoneConfig | undefined;
  viewer: UsageViewer;
  sendJson: Send;
  audit: (event: Record<string, unknown>) => void;
}): void {
  const { url, res, viewer, sendJson } = input;
  if (input.method !== "GET") {
    sendJson(res, 405, { ok: false, error: "usage is read with GET" });
    return;
  }
  const ledger = gatewayUsageLedger();
  if (!ledger) {
    sendJson(res, 503, { ok: false, error: "the usage ledger can't be opened" });
    return;
  }
  const prices = usagePriceTable(input.config?.usage);
  const scope = viewer.admin ? "all" : "own";
  const filtered = usageFilterForViewer(url.searchParams, viewer);
  if ("error" in filtered) {
    sendJson(res, filtered.status, { ok: false, error: filtered.error });
    return;
  }
  const { filter } = filtered;
  try {
    if (url.pathname === "/admin/usage/summary") {
      const groupBy = url.searchParams.get("groupBy") ?? undefined;
      if (groupBy !== undefined && !(USAGE_GROUP_BY as readonly string[]).includes(groupBy)) {
        sendJson(res, 400, { ok: false, error: `groupBy is one of ${USAGE_GROUP_BY.join(", ")}` });
        return;
      }
      const sort = url.searchParams.get("sort") ?? undefined;
      if (sort !== undefined && !["cost", "tokens", "key"].includes(sort)) {
        sendJson(res, 400, { ok: false, error: "sort is cost, tokens or key" });
        return;
      }
      const limit = parseLimit(url.searchParams.get("limit"), 500);
      if (limit === false) {
        sendJson(res, 400, { ok: false, error: "limit is a whole number from 1 to 500" });
        return;
      }
      const summary = ledger.summary({ filter, prices, groupBy: groupBy as UsageGroupBy | undefined, sort: sort as "cost" | "tokens" | "key" | undefined, limit, cursor: url.searchParams.get("cursor") ?? undefined });
      sendJson(res, 200, { ok: true, scope, currency: "USD", filter: publicFilter(filter), ...(groupBy ? { groupBy } : {}), ...summary });
      return;
    }
    const conversation = /^\/admin\/usage\/conversations\/([^/]+)$/.exec(url.pathname);
    if (conversation) {
      let id: string;
      try {
        id = decodeURIComponent(conversation[1]!);
      } catch {
        sendJson(res, 400, { ok: false, error: "the conversation id is not valid URL encoding" });
        return;
      }
      if (!id || id.length > MAX_PARAM_CHARS) {
        sendJson(res, 400, { ok: false, error: "not a conversation id" });
        return;
      }
      const calls = ledger.conversationCalls(id, { ...filter, conversationId: undefined }, prices);
      // A conversation with none of this viewer's calls is not found, whoever else's it is.
      if (calls.length === 0) {
        sendJson(res, 404, { ok: false, error: "no usage for that conversation", code: "usage_not_found" });
        return;
      }
      const detail = usageConversationDetail(calls, prices);
      const shown = (list: UsageCall[]) => list.map((call) => usageCallForViewer(call, viewer));
      sendJson(res, 200, {
        ok: true,
        scope,
        currency: "USD",
        conversationId: id,
        totals: detail.totals,
        turns: detail.turns.map((turn) => ({
          runId: turn.runId,
          at: turn.at,
          agentId: turn.agentId,
          ...(viewer.admin ? { personaId: turn.personaId } : {}),
          userId: turn.userId,
          totals: turn.totals,
          calls: shown(turn.calls),
          children: turn.children.map((child) => ({ runId: child.runId, at: child.at, agentId: child.agentId, totals: child.totals, calls: shown(child.calls) })),
        })),
        other: shown(detail.other),
      });
      return;
    }
    if (url.pathname === "/admin/usage/export.csv") {
      const groupBy = url.searchParams.get("groupBy") ?? undefined;
      if (groupBy !== undefined && !(USAGE_GROUP_BY as readonly string[]).includes(groupBy)) {
        sendJson(res, 400, { ok: false, error: `groupBy is one of ${USAGE_GROUP_BY.join(", ")}` });
        return;
      }
      let body: string;
      let rows = 0;
      let truncated = false;
      if (groupBy) {
        const summary = ledger.summary({ filter, prices, groupBy: groupBy as UsageGroupBy, limit: 500 });
        const groups = [...(summary.groups ?? [])];
        let next = summary.next;
        while (next && groups.length < CSV_MAX_ROWS) {
          const page = ledger.summary({ filter, prices, groupBy: groupBy as UsageGroupBy, limit: 500, cursor: next });
          groups.push(...(page.groups ?? []));
          next = page.next;
        }
        truncated = Boolean(next);
        rows = groups.length;
        body = usageGroupsCsv(groups);
      } else {
        const omit = viewer.admin ? [] : ["persona"];
        let page = ledger.calls({ filter, prices, limit: 5000 });
        const parts = [usageCallsCsv(page.calls, omit)];
        rows = page.calls.length;
        while (page.next && rows < CSV_MAX_ROWS) {
          page = ledger.calls({ filter, prices, limit: 5000, cursor: page.next });
          parts.push(usageCallsCsv(page.calls, omit));
          rows += page.calls.length;
        }
        truncated = Boolean(page.next);
        body = parts[0]!.header + parts.map((part) => part.lines).join("");
      }
      input.audit({ action: "usage_exported", scope, groupBy: groupBy ?? null, rows, truncated, filter: publicFilter(filter) });
      res.writeHead(200, {
        "content-type": "text/csv; charset=utf-8",
        "content-disposition": `attachment; filename="usage${groupBy ? `-by-${groupBy}` : ""}.csv"`,
        "cache-control": "no-store",
        "x-content-type-options": "nosniff",
        "x-mindstone-usage-rows": String(rows),
        ...(truncated ? { "x-mindstone-usage-truncated": "true" } : {}),
      });
      res.end(body);
      return;
    }
    const document = /^\/admin\/usage\/export\.(docx|pdf)$/.exec(url.pathname);
    if (document) {
      // The report as Word or PDF (#323): the dashboard's totals and groupings for the same filter and
      // viewer, the most expensive chats, and the prices used.
      const format = document[1] as "docx" | "pdf";
      const view = url.searchParams.get("groupBy") ?? "day";
      if (!(USAGE_REPORT_VIEWS as readonly string[]).includes(view)) {
        sendJson(res, 400, { ok: false, error: `groupBy is one of ${USAGE_REPORT_VIEWS.join(", ")}` });
        return;
      }
      const report = buildUsageReport({ ledger, filter, prices, admin: viewer.admin, view: view as UsageReportView, now: new Date() });
      const body = format === "docx" ? renderDocx(report.document) : renderPdf(report.document);
      input.audit({ action: "usage_exported", format, scope, groupBy: view, rows: report.rows, truncated: report.truncated, filter: publicFilter(filter) });
      res.writeHead(200, {
        "content-type": format === "docx" ? "application/vnd.openxmlformats-officedocument.wordprocessingml.document" : "application/pdf",
        "content-disposition": `attachment; filename="usage-report-by-${view}.${format}"`,
        "content-length": String(body.length),
        "cache-control": "no-store",
        "x-content-type-options": "nosniff",
        "x-mindstone-usage-rows": String(report.rows),
        ...(report.truncated ? { "x-mindstone-usage-truncated": "true" } : {}),
      });
      res.end(body);
      return;
    }
    if (url.pathname === "/admin/usage/models") {
      // A model's price, as the report uses it: a source holding a credential (stored before the check)
      // is hidden as on the price table route, and a non-admin gets no source at all (the price table is
      // an admin's; My usage shows costs, not where prices came from).
      const models = ledger.models(filter, prices).map((model) => {
        if (!model.price) return model;
        const shown = priceTableForDisplay([model.price])[0] as Record<string, unknown>;
        if (!viewer.admin) {
          const { source: _source, asOf: _asOf, ...numbers } = shown;
          return { ...model, price: numbers };
        }
        return { ...model, price: shown };
      });
      sendJson(res, 200, { ok: true, scope, currency: "USD", models });
      return;
    }
  } catch (error) {
    if (error instanceof UsageQueryError) {
      sendJson(res, 400, { ok: false, error: error.message });
      return;
    }
    throw error;
  }
  sendJson(res, 404, { ok: false, error: "not found", code: "endpoint_not_found" });
}

function publicFilter(filter: UsageFilter): Record<string, string> {
  return Object.fromEntries(Object.entries({
    from: filter.from, to: filter.to, user: filter.userId, agent: filter.agentId, model: filter.model, purpose: filter.purpose, conversation: filter.conversationId,
  }).filter((entry): entry is [string, string] => typeof entry[1] === "string"));
}
