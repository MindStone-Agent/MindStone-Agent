/**
 * The usage price table (#323): `usage.prices` in the config, edited by an admin in the Console.
 *
 * One entry per model, named as the ledger names it (`provider/model`, e.g. `enterprise-azure/gpt-4o`
 * or `ollama/nomic-embed-text`), with prices in US dollars per million tokens and where each price
 * came from (`source`) and when (`asOf`). There are no built-in prices: a model with no entry is
 * unpriced and its cost is null, never a guess.
 *
 * - `cached` prices input tokens read from the provider's cache, `cacheWrite` those written to it;
 *   either one left out is charged at the `input` price (what a provider without a cache discount
 *   charges).
 * - `referencePrice: true` marks a subscription or local model's entry as a reference price: the
 *   report shows its cost separately, labelled as a would-be cost, never added to the metered total.
 * - A cost is worked out when the report is read, from the table as it is then, so a corrected price
 *   corrects past rows too; the price's `asOf` is shown with it.
 */

import { redactSecrets } from "../memory/redact.js";

export type UsagePrice = {
  model: string;
  /** USD per million input tokens (not read from a cache). */
  input: number;
  /** USD per million output tokens (reasoning included). */
  output: number;
  /** USD per million input tokens read from the cache; the input price when left out. */
  cached?: number;
  /** USD per million input tokens written to the cache; the input price when left out. */
  cacheWrite?: number;
  /** Where the price came from (a price page, a contract, an Azure price sheet). */
  source: string;
  /** The date the price was read, YYYY-MM-DD. */
  asOf: string;
  /** A subscription or local model: a would-be cost at this price, shown apart from metered cost. */
  referencePrice?: boolean;
};

export type MindStoneUsageConfig = {
  /** Rows older than this many days are deleted. Absent: kept forever. */
  retentionDays?: number;
  prices?: UsagePrice[];
};

export const USAGE_MAX_PRICES = 500;
export const USAGE_MAX_RETENTION_DAYS = 36_500;
const PRICE_CAP = 1_000_000;
const MODEL_NAME = /^[^/\s]{1,100}\/\S{1,200}$/;
const AS_OF = /^\d{4}-\d{2}-\d{2}$/;

const isPrice = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= PRICE_CAP;
const isOneLine = (value: unknown, max: number): value is string => typeof value === "string" && value.trim().length > 0 && value.length <= max && !/[\r\n\u0000-\u001f\u007f]/.test(value);

/**
 * A price's `source` is a citation (a price page, a contract name), shown unmasked to admins and in the
 * price table route, so it must never hold a credential. Refused, never masked: a URL with userinfo
 * (`user:pass@`), a query parameter named like a credential (token, key, secret, password, signature,
 * auth, credential: `api_key=`, `X-Amz-Signature=`), or anything the secret redactor would change.
 */
const URL_USERINFO = /[a-z][a-z0-9+.-]*:\/\/[^\s/?#@]*@/i;
const CREDENTIAL_PARAM = /[?&;#][a-z0-9_.-]*(?:token|key|secret|passw(?:or)?d|pwd|signature|sig|auth|credential)[a-z0-9_.-]*=/i;
export const PRICE_SOURCE_CREDENTIAL = "a price source is a citation; remove the credential";

export function priceSourceHasCredential(source: string): boolean {
  return URL_USERINFO.test(source) || CREDENTIAL_PARAM.test(source) || redactSecrets(source) !== source;
}

function validDate(value: string): boolean {
  if (!AS_OF.test(value)) return false;
  const parsed = new Date(`${value}T00:00:00Z`);
  return !Number.isNaN(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value;
}

/** What is wrong with a `usage` section, as config issues (empty when it is valid or absent). */
export function usageConfigIssues(usage: unknown): string[] {
  if (usage === undefined) return [];
  if (!usage || typeof usage !== "object" || Array.isArray(usage)) return ["usage must be an object"];
  const issues: string[] = [];
  const section = usage as Record<string, unknown>;
  for (const key of Object.keys(section)) {
    if (key !== "retentionDays" && key !== "prices") issues.push(`usage.${key.slice(0, 64)} is not a usage setting (retentionDays, prices)`);
  }
  const days = section.retentionDays;
  if (days !== undefined && !(typeof days === "number" && Number.isInteger(days) && days >= 1 && days <= USAGE_MAX_RETENTION_DAYS)) {
    issues.push(`usage.retentionDays must be a whole number of days from 1 to ${USAGE_MAX_RETENTION_DAYS}, or left out to keep everything`);
  }
  const prices = section.prices;
  if (prices === undefined) return issues;
  if (!Array.isArray(prices)) return [...issues, "usage.prices must be a list"];
  if (prices.length > USAGE_MAX_PRICES) issues.push(`usage.prices holds at most ${USAGE_MAX_PRICES} entries`);
  const seen = new Set<string>();
  prices.slice(0, USAGE_MAX_PRICES).forEach((entry, index) => {
    const at = `usage.prices[${index}]`;
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      issues.push(`${at} must be an object`);
      return;
    }
    const price = entry as Record<string, unknown>;
    for (const key of Object.keys(price)) {
      if (!["model", "input", "output", "cached", "cacheWrite", "source", "asOf", "referencePrice"].includes(key)) issues.push(`${at}.${key.slice(0, 64)} is not a price field`);
    }
    if (typeof price.model !== "string" || !MODEL_NAME.test(price.model)) issues.push(`${at}.model must name a model as provider/model`);
    else if (seen.has(price.model)) issues.push(`${at}.model ${price.model} is priced twice`);
    else seen.add(price.model);
    for (const key of ["input", "output"] as const) {
      if (!isPrice(price[key])) issues.push(`${at}.${key} must be a price in USD per million tokens, from 0 to ${PRICE_CAP}`);
    }
    for (const key of ["cached", "cacheWrite"] as const) {
      if (price[key] !== undefined && !isPrice(price[key])) issues.push(`${at}.${key} must be a price in USD per million tokens, or left out`);
    }
    if (!isOneLine(price.source, 200)) issues.push(`${at}.source must say where the price came from (one line, at most 200 characters)`);
    else if (priceSourceHasCredential(price.source)) issues.push(`${at}.source: ${PRICE_SOURCE_CREDENTIAL}`);
    if (typeof price.asOf !== "string" || !validDate(price.asOf)) issues.push(`${at}.asOf must be the date the price was read, as YYYY-MM-DD`);
    if (price.referencePrice !== undefined && typeof price.referencePrice !== "boolean") issues.push(`${at}.referencePrice must be true or false`);
  });
  return issues;
}

/** The valid entries of the price table, by model. An invalid entry prices nothing. */
export function usagePriceTable(usage: unknown): Map<string, UsagePrice> {
  const table = new Map<string, UsagePrice>();
  const prices = usage && typeof usage === "object" ? (usage as { prices?: unknown }).prices : undefined;
  if (!Array.isArray(prices)) return table;
  for (const entry of prices.slice(0, USAGE_MAX_PRICES)) {
    if (usageConfigIssues({ prices: [entry] }).length > 0) continue;
    const price = entry as UsagePrice;
    if (!table.has(price.model)) table.set(price.model, price);
  }
  return table;
}

/** The retention period in days, or undefined: keep everything. */
export function usageRetentionDays(usage: unknown): number | undefined {
  const days = usage && typeof usage === "object" ? (usage as { retentionDays?: unknown }).retentionDays : undefined;
  return typeof days === "number" && Number.isInteger(days) && days >= 1 && days <= USAGE_MAX_RETENTION_DAYS ? days : undefined;
}

export type UsageTokenCounts = { inputTokens: number; outputTokens: number; cachedTokens: number; cacheWriteTokens: number };

/** The cost in USD of these counts at this price. */
export function usageCost(counts: UsageTokenCounts, price: UsagePrice): number {
  const cached = price.cached ?? price.input;
  const cacheWrite = price.cacheWrite ?? price.input;
  return (counts.inputTokens * price.input + counts.cachedTokens * cached + counts.cacheWriteTokens * cacheWrite + counts.outputTokens * price.output) / 1_000_000;
}
