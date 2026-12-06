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
 * A price's `source` is a citation (a price page, a contract name), shown unmasked to admins by the price
 * table route, so a save must never put a credential there. Refused, never masked: a URL with userinfo
 * (`user:pass@`), a query parameter named as a credential (a credential word such as token, secret or
 * signature in its name; key after api, secret, client, access and the like; not `max_tokens=`,
 * `sortKey=` or `keyword=`), or anything the secret redactor would change.
 * Checked by the price table route on the entries a save adds or changes (priceTableSourceIssues), not
 * by the whole-config check: a source stored before the check existed must not block other settings.
 */
const URL_USERINFO = /[a-z][a-z0-9+.-]*:\/\/[^\s/?#@]*@/i;
/** Words that make a parameter a credential wherever they appear in its name. */
const CREDENTIAL_WORDS = ["token", "secret", "password", "passwd", "passphrase", "pwd", "signature", "credential", "credentials", "jwt"];
/** Words after which "key" names a credential (`api_key`, `x-api-key`, `secret_key`), but not `sortKey`. */
const KEY_PREFIXES = [
  "api", "secret", "client", "app", "application", "access", "private", "subscription", "signing", "master",
  "account", "auth", "consumer", "shared", "license", "licence", "user", "session", "encryption", "storage",
];
/** Whole names that are credentials on their own. */
const CREDENTIAL_NAMES = new Set(["key", "sig", "auth", "authorization", "pass", "apikey", "sessionid", "jsessionid", "phpsessid", "sas"]);
const QUERY_PARAM = /[?&;#]([^=&;#\s]+)=/g;

/** A parameter name's words: split at separators and case changes (`AWSAccessKeyId` is aws, access, key, id). */
function nameWords(name: string): string[] {
  return name
    .replace(/([A-Z]+)([A-Z][a-z])/g, "$1_$2")
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .toLowerCase()
    .split(/[^a-z0-9]+/)
    .filter(Boolean);
}

/** A credential's letters with an optional word break between each, so `pass|word` is still password. */
function spelled(credential: string): string {
  return credential.split("").join("\\|?");
}
/** A plural `s` that ends its word, digits after it allowed (`tokens`, `tokens|per`, `tokens2`). */
const PLURAL = "\\|?s\\d*(?:\\||$)";
/**
 * A name judged as its words written together, with the word breaks marked by "|" (`api|key|v2`), so a
 * name written as one run (`accesstoken`, `apikeyv2`, `pwdhash`) is judged as it would be if split, and a
 * credential split oddly (`pass_word`) still is. Refused: a credential word, a key after a key prefix, or
 * sessionid, anywhere, whatever follows; or a word that starts with secret, password or passphrase.
 * Allowed after the credential, and only these: a plural `s` that ends its word (`maxtokens`,
 * `tokens_per_minute`, `tokens2`, but not `tokensig` or `pwdsalt`); after token, -ize, -ise and the like
 * (`tokenizer`); after a prefixed key, word or note (`user_keyword`); after sessionid, le (`session_idle`).
 */
const CREDENTIAL_RUN = new RegExp(
  [
    `(?:${CREDENTIAL_WORDS.filter((word) => word !== "token").map(spelled).join("|")})(?!${PLURAL})`,
    `${spelled("token")}(?!${PLURAL}|\\|?i[sz](?:e|ation|ing))`,
    `(?:${KEY_PREFIXES.map((prefix) => spelled(`${prefix}key`)).join("|")})(?!${PLURAL}|\\|?(?:word|note))`,
    `${spelled("sessionid")}(?!${PLURAL}|\\|?le)`,
    "(?:^|\\|)(?:secret|password|passwd|passphrase)",
  ].join("|"),
);

function isCredentialName(name: string): boolean {
  const words = nameWords(name);
  if (words.length === 0) return false;
  const joined = words.join("");
  if (CREDENTIAL_NAMES.has(joined)) return true;
  if (words.some((word) => CREDENTIAL_WORDS.includes(word))) return true;
  if (words.some((word, index) => word === "key" && index > 0 && KEY_PREFIXES.includes(words[index - 1]!))) return true;
  // Names written as one run (`accesskey`, `sessiontoken`), or partly so (`oauth_consumerkey`, `pass_word`).
  return CREDENTIAL_RUN.test(words.join("|"));
}
export const PRICE_SOURCE_CREDENTIAL = "a price source is a citation; remove the credential";
/** What the price table route shows instead of a stored source that holds a credential. */
export const PRICE_SOURCE_HIDDEN = "[hidden: this source held a credential; replace it with a citation]";

export function priceSourceHasCredential(source: string): boolean {
  if (URL_USERINFO.test(source) || redactSecrets(source) !== source) return true;
  for (const match of source.matchAll(QUERY_PARAM)) {
    let name = match[1]!;
    try {
      name = decodeURIComponent(name);
    } catch {
      // not valid percent-encoding: judge it as written
    }
    if (isCredentialName(name)) return true;
  }
  return false;
}

/**
 * The credential refusals for a price table save: only the entries that differ from the stored table
 * (added, or changed in any field) are judged, so a stored entry sent back unchanged never blocks a save.
 */
export function priceTableSourceIssues(next: unknown[], stored: unknown[]): string[] {
  const kept = new Set(stored.map((entry) => JSON.stringify(entry)));
  const issues: string[] = [];
  next.forEach((entry, index) => {
    if (kept.has(JSON.stringify(entry))) return;
    const source = (entry as { source?: unknown } | null)?.source;
    if (typeof source === "string" && priceSourceHasCredential(source)) issues.push(`usage.prices[${index}].source: ${PRICE_SOURCE_CREDENTIAL}`);
  });
  return issues;
}

/** The table as the route shows it: a stored source that holds a credential is hidden, never sent. */
export function priceTableForDisplay(prices: unknown[]): unknown[] {
  return prices.map((entry) => {
    const source = (entry as { source?: unknown } | null)?.source;
    return typeof source === "string" && priceSourceHasCredential(source) ? { ...(entry as object), source: PRICE_SOURCE_HIDDEN } : entry;
  });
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
