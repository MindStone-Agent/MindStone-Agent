/**
 * The usage report as a document (MindStone-Agent #323: "the same report as PDF and Word, plus CSV, for
 * any date range and filter"). It reads the ledger as the dashboard does, for the same filter and the
 * same viewer, and says the same things the same way: an unpriced model's cost is "Unpriced", never $0;
 * a partly priced total shows its unpriced calls; a would-be cost is apart from the cost and labelled.
 * No message text: the ledger holds counts and ids only.
 */
import {
  USAGE_GROUP_BY,
  priceTableForDisplay,
  type UsageFilter,
  type UsageGroupBy,
  type UsageLedger,
  type UsagePrice,
} from "@mindstone-agent/core";
import type { ReportColumn, ReportDocument, ReportTable } from "./report-document.js";

/** The groupings a report can be made by: the ledger's, plus weeks and months rolled up from days. */
export const USAGE_REPORT_VIEWS = [...USAGE_GROUP_BY, "week", "month"] as const;
export type UsageReportView = (typeof USAGE_REPORT_VIEWS)[number];

/** Rows a report's table carries at most; the rest are counted in a note under it. */
export const REPORT_MAX_ROWS = 500;
/** The most expensive chats a report lists. */
export const REPORT_TOP_CHATS = 10;

type Totals = ReturnType<UsageLedger["summary"]>["totals"];
type Group = Totals & { key: string | null };

const PURPOSE_LABELS: Record<string, string> = {
  chat_reply: "Chat reply",
  tool_round: "Tool round",
  delegate_child: "Delegated work",
  title: "Chat title",
  summary: "Chat summary",
  compaction: "Compaction",
  memory_embed: "Memory indexing",
  memory_recall: "Memory recall",
  kb_embed: "Document indexing",
  kb_recall: "Document search",
  embed_probe: "Embedding check",
  memory_decision: "Learning: what to remember",
  memory_writer: "Learning: writing memories",
  working_note_decision: "Working note: what to keep",
  working_note_writer: "Working note: writing it",
  recall_relevance: "Recall check: is a memory relevant",
  experiential_weighting: "Use check: did the reply use and depend on a memory",
  vision_describe: "Image description",
  provider_test: "Provider test",
  skill_builder: "Skill Builder",
  proposal_repair: "Proposal repair: correcting an invalid proposal block",
};

const VIEW_TITLES: Record<UsageReportView, string> = {
  day: "By day",
  week: "By week (Monday to Sunday, UTC)",
  month: "By month",
  user: "By user",
  agent: "By agent",
  model: "By model",
  purpose: "By task",
  conversation: "Chats, most expensive first",
};

const KEY_LABELS: Record<UsageReportView, string> = {
  day: "Day",
  week: "Week of",
  month: "Month",
  user: "User",
  agent: "Agent",
  model: "Model",
  purpose: "Task",
  conversation: "Chat",
};

const NONE_LABELS: Partial<Record<UsageReportView, string>> = {
  user: "No user (background work)",
  agent: "No agent",
  conversation: "Outside a chat (a provider test, background work)",
};

/** US dollars, as the Console shows them: cents for a dollar or more, otherwise four places. */
export function reportMoney(value: number): string {
  const digits = value !== 0 && Math.abs(value) < 1 ? 4 : 2;
  return new Intl.NumberFormat("en-US", { style: "currency", currency: "USD", minimumFractionDigits: digits, maximumFractionDigits: digits }).format(value);
}

function count(value: number): string {
  return new Intl.NumberFormat("en-US").format(value);
}

/**
 * A total's cost as words, as the Console's costText: "—" with no calls (or only reference-priced
 * ones, which have no metered cost), "Unpriced" when no call is priced, and the priced figure plus
 * its unpriced calls when some are.
 */
export function reportCost(totals: Pick<Totals, "cost" | "unpricedCalls" | "pricing">): string {
  if (totals.pricing === "none") return "—";
  if (totals.pricing === "unpriced") return "Unpriced";
  const figure = totals.cost === null ? null : reportMoney(totals.cost);
  if (totals.pricing === "partial") {
    const unpriced = `+ ${count(totals.unpricedCalls)} unpriced calls`;
    return figure === null ? unpriced : `${figure} ${unpriced}`;
  }
  return figure ?? "—";
}

function wouldBe(totals: Pick<Totals, "referenceCost">): string {
  return totals.referenceCost === null ? "—" : reportMoney(totals.referenceCost);
}

const COUNTS = ["calls", "inputTokens", "outputTokens", "cachedTokens", "cacheWriteTokens", "reasoningTokens", "totalTokens", "estimatedCalls", "unpricedCalls"] as const;

function emptyGroup(key: string): Group {
  return { key, calls: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0, totalTokens: 0, estimatedCalls: 0, cost: null, referenceCost: null, unpricedCalls: 0, pricing: "none" };
}

/** Adds `more` into `into` as the ledger adds calls: a cost stays null until something priced is added. */
function addInto(into: Group, more: Group): Group {
  const sum: Group = { ...into };
  for (const field of COUNTS) sum[field] = into[field] + more[field];
  const plus = (a: number | null, b: number | null) => (a === null && b === null ? null : Math.round(((a ?? 0) + (b ?? 0)) * 1e8) / 1e8);
  sum.cost = plus(into.cost, more.cost);
  sum.referenceCost = plus(into.referenceCost, more.referenceCost);
  sum.pricing = sum.calls === 0 ? "none" : sum.unpricedCalls === 0 ? "priced" : sum.unpricedCalls === sum.calls ? "unpriced" : "partial";
  return sum;
}

/** The Monday (UTC) of a day "YYYY-MM-DD". */
export function reportWeekOf(day: string): string {
  const date = new Date(`${day}T00:00:00Z`);
  if (Number.isNaN(date.getTime())) return day;
  date.setUTCDate(date.getUTCDate() - ((date.getUTCDay() + 6) % 7));
  return date.toISOString().slice(0, 10);
}

/** Day groups rolled up into weeks (keyed by their Monday) or months ("YYYY-MM"), newest first. */
export function rollUpDays(days: Group[], by: "week" | "month"): Group[] {
  const buckets = new Map<string, Group>();
  for (const day of days) {
    if (day.key === null) continue;
    const key = by === "week" ? reportWeekOf(day.key) : day.key.slice(0, 7);
    buckets.set(key, { ...addInto(buckets.get(key) ?? emptyGroup(key), day), key });
  }
  return [...buckets.values()].sort((a, b) => (b.key ?? "").localeCompare(a.key ?? ""));
}

/** Every group of a grouping, page by page, up to `cap` (and whether there were more). */
function allGroups(ledger: UsageLedger, filter: UsageFilter, prices: Map<string, UsagePrice>, groupBy: UsageGroupBy, cap: number, sort?: "cost"): { groups: Group[]; more: boolean } {
  let page = ledger.summary({ filter, prices, groupBy, limit: Math.min(500, cap), ...(sort ? { sort } : {}) });
  const groups: Group[] = [...(page.groups ?? [])];
  while (page.next && groups.length < cap) {
    page = ledger.summary({ filter, prices, groupBy, limit: Math.min(500, cap - groups.length), cursor: page.next, ...(sort ? { sort } : {}) });
    groups.push(...(page.groups ?? []));
  }
  return { groups, more: Boolean(page.next) };
}

const GROUP_COLUMNS: ReportColumn[] = [
  { label: "Calls", align: "right" },
  { label: "Input tokens", align: "right" },
  { label: "Output tokens", align: "right" },
  { label: "Cached tokens", align: "right" },
  { label: "Cost", align: "right" },
  { label: "Would-be cost", align: "right" },
];

function keyText(view: UsageReportView, key: string | null): string {
  if (key === null) return NONE_LABELS[view] ?? "None";
  if (view === "purpose") return PURPOSE_LABELS[key] ?? key;
  return key;
}

function groupTable(view: UsageReportView, groups: Group[], more: boolean, title = VIEW_TITLES[view]): ReportTable {
  return {
    title,
    columns: [{ label: KEY_LABELS[view] }, ...GROUP_COLUMNS],
    rows: groups.map((group) => [
      keyText(view, group.key),
      count(group.calls),
      count(group.inputTokens),
      count(group.outputTokens),
      count(group.cachedTokens),
      reportCost(group),
      wouldBe(group),
    ]),
    ...(more ? { note: `Only the first ${count(groups.length)} rows are shown: narrow the dates or filters for the rest.` } : {}),
  };
}

export type UsageReportInput = {
  ledger: UsageLedger;
  filter: UsageFilter;
  prices: Map<string, UsagePrice>;
  /** An admin's report covers everyone (or the user filtered on); anyone else's, only their own usage. */
  admin: boolean;
  view: UsageReportView;
  now: Date;
};

/** The usage report, ready to be written as Word or PDF. */
export function buildUsageReport(input: UsageReportInput): { document: ReportDocument; rows: number; truncated: boolean } {
  const { ledger, filter, prices, view } = input;
  const totals = ledger.summary({ filter, prices }).totals;
  const lines: Array<[string, string]> = [
    ["Made", `${input.now.toISOString().slice(0, 16).replace("T", " ")} UTC`],
    ["Covers", input.admin ? (filter.userId ? `User ${filter.userId}` : "Everyone's usage") : "Your own usage"],
    ["Dates (UTC)", filter.from || filter.to ? `${filter.from ?? "the first recorded call"} to ${filter.to ?? "now"}` : "All recorded usage"],
  ];
  if (filter.agentId) lines.push(["Agent", filter.agentId]);
  if (filter.model) lines.push(["Model", filter.model]);
  if (filter.purpose) lines.push(["Task", PURPOSE_LABELS[filter.purpose] ?? filter.purpose]);
  if (filter.conversationId) lines.push(["Chat", filter.conversationId]);
  lines.push(["Grouped by", VIEW_TITLES[view].replace(/^By /, "").replace(/^Chats, most expensive first$/, "chat")]);

  const totalLines: Array<[string, string]> = [
    ["Cost", reportCost(totals)],
    ["Would-be cost", wouldBe(totals)],
    ["Model calls", count(totals.calls)],
    ["Input tokens", count(totals.inputTokens)],
    ["Output tokens", count(totals.outputTokens)],
    ["Cached tokens", count(totals.cachedTokens)],
    ["Cache-write tokens", count(totals.cacheWriteTokens)],
    ["Reasoning tokens", count(totals.reasoningTokens)],
  ];
  if (totals.estimatedCalls > 0) totalLines.push(["Calls with estimated counts", `${count(totals.estimatedCalls)} (the provider reported none)`]);

  const tables: ReportTable[] = [];
  let rows = 0;
  let truncated = false;
  const add = (table: ReportTable, more: boolean) => {
    tables.push(table);
    rows += table.rows.length;
    truncated ||= more;
  };
  if (view === "week" || view === "month") {
    // Days are rolled up here, so every day is read (a day a row; years of days stay small).
    const days = allGroups(ledger, filter, prices, "day", 100_000);
    const rolled = rollUpDays(days.groups, view);
    add(groupTable(view, rolled.slice(0, REPORT_MAX_ROWS), days.more || rolled.length > REPORT_MAX_ROWS), days.more || rolled.length > REPORT_MAX_ROWS);
  } else {
    const chosen = allGroups(ledger, filter, prices, view, REPORT_MAX_ROWS);
    add(groupTable(view, chosen.groups, chosen.more), chosen.more);
  }
  // The dashboard's other views, so one document answers what the page does.
  for (const other of ["model", "purpose"] as const) {
    if (view === other) continue;
    const groups = allGroups(ledger, filter, prices, other, REPORT_MAX_ROWS);
    add(groupTable(other, groups.groups, groups.more), groups.more);
  }
  if (view !== "conversation") {
    const top = ledger.summary({ filter, prices, groupBy: "conversation", sort: "cost", limit: REPORT_TOP_CHATS });
    add(groupTable("conversation", top.groups ?? [], false, `The ${REPORT_TOP_CHATS} most expensive chats`), false);
  }

  // The prices the costs were worked out with. A stored source that held a credential is shown hidden,
  // as on the price table route; a non-admin gets no source or date, as on /admin/usage/models.
  const models = ledger.models(filter, prices);
  const priceRows = models.map((model) => {
    if (!model.price) return input.admin ? [model.model, count(model.calls), "Unpriced", "", ""] : [model.model, count(model.calls), "Unpriced"];
    const shown = priceTableForDisplay([model.price])[0] as UsagePrice;
    const price = `${reportMoney(shown.input)} in, ${reportMoney(shown.output)} out${shown.referencePrice ? " (reference)" : ""}`;
    return input.admin ? [model.model, count(model.calls), price, shown.source, shown.asOf] : [model.model, count(model.calls), price];
  });
  add(
    {
      title: "Prices used (USD per million tokens)",
      columns: [{ label: "Model" }, { label: "Calls", align: "right" }, { label: "Price" }, ...(input.admin ? [{ label: "Source" }, { label: "As of" }] : [])],
      rows: priceRows,
    },
    false,
  );

  const notes = [
    "Costs are worked out when the report is made, from the price table as it is then.",
    "Unpriced: a model with no price set. Its calls' cost is unknown and isn't counted; it isn't $0. An admin sets prices in the price table.",
    "Would-be cost: what subscription or local models would cost at the reference price an admin chose. It isn't billed and isn't in Cost.",
    "No message text is in this report: the usage ledger records counts and ids only.",
  ];
  return {
    document: { title: "Usage and cost report", lines, totalsTitle: "Totals", totals: totalLines, tables, notesTitle: "Notes", notes },
    rows,
    truncated,
  };
}
