import { findSecretSpans } from "../memory/redact.js";
import type { ClassificationPolicy } from "./config.js";
import { levelRank } from "./levels.js";
import { CLASSIFICATION_DETECTOR_CATEGORIES, type ClassificationDetectorCategory } from "./types.js";

/** A detector hit: a half-open [start, end) span of the scanned text. Never the text itself. */
export type ClassificationDetectorHit = { category: ClassificationDetectorCategory; start: number; end: number };

export type DetectClassifiedOptions = {
  /** Categories to run. Absent means all; a category set to false is skipped. */
  categories?: Partial<Record<ClassificationDetectorCategory, boolean>>;
};

/*
 * Every detector stays linear in the length of the text (§2.5): it runs inline on prompts, tool
 * results, uploads and ingest entries. The rule is the one memory/redact.ts states. Each regular
 * expression below either matches a fixed or bounded length, or takes a whole unambiguous run and
 * has nothing after it to fail on, and can start only where the character before it is not part of
 * the run, so the scan never revisits a run. The checks that need more than a shape (Luhn, issuer,
 * SSN ranges, IBAN length and mod-97) run in code over bounded windows. scripts/smoke-classification.sh
 * times each detector on adversarial text built from its own shape, beside scripts/smoke-redact.sh.
 */

// A run of digit groups split by single separators (space, tab, no-break space or hyphen; not a dot,
// which turns IP addresses, versions and prices into candidates). No lookahead: the boundary after
// the run is checked in code, so a failed match never backtracks.
const DIGIT_RUN = /(?<![0-9A-Za-z])[0-9]+(?:[ \t\u00a0-][0-9]+)*/g;
const CARD_SEPARATOR = /[ \t\u00a0-]/;
// ddd-dd-dddd: fixed length, so each start costs at most eleven steps.
const SSN = /(?<![0-9A-Za-z-])([0-9]{3})-([0-9]{2})-([0-9]{4})(?![0-9A-Za-z]|-[0-9A-Za-z])/g;
// An IBAN's first four characters; the rest is read in code, up to the country's length.
const IBAN_START = /(?<![0-9A-Za-z])([A-Za-z]{2})([0-9]{2})/g;

const CARD_MIN_DIGITS = 13;
const CARD_MAX_DIGITS = 19;

function luhnValid(digits: string): boolean {
  let sum = 0;
  let double = false;
  for (let index = digits.length - 1; index >= 0; index -= 1) {
    let digit = digits.charCodeAt(index) - 48;
    if (double) {
      digit *= 2;
      if (digit > 9) digit -= 9;
    }
    sum += digit;
    double = !double;
  }
  return sum % 10 === 0;
}

/**
 * Issuer prefix and length (ISO/IEC 7812 ranges of the major networks). A Luhn-valid number with no
 * known issuer prefix, or the wrong length for its issuer, is not counted.
 */
export function cardIssuerMatches(digits: string): boolean {
  const n = digits.length;
  const p2 = Number(digits.slice(0, 2));
  const p3 = Number(digits.slice(0, 3));
  const p4 = Number(digits.slice(0, 4));
  if (digits[0] === "4") return n === 13 || n === 16 || n === 19; // Visa
  if ((p2 >= 51 && p2 <= 55) || (p4 >= 2221 && p4 <= 2720)) return n === 16; // Mastercard
  if (p2 === 34 || p2 === 37) return n === 15; // American Express
  if (p4 >= 2200 && p4 <= 2204) return n >= 16 && n <= 19; // Mir
  if ((p4 === 6011 || (p3 >= 644 && p3 <= 649) || p2 === 65) && n >= 16) return n <= 19; // Discover
  if (p4 >= 3528 && p4 <= 3589) return n >= 16 && n <= 19; // JCB
  if ((p3 >= 300 && p3 <= 305) || p3 === 309 || p2 === 36 || p2 === 38 || p2 === 39) return n >= 14 && n <= 19; // Diners Club
  if (p2 === 62) return n >= 16 && n <= 19; // UnionPay
  if (p2 === 50 || (p2 >= 56 && p2 <= 69)) return n >= 13 && n <= 19; // Maestro
  return false;
}

function isAlnum(char: string | undefined): boolean {
  return char !== undefined && /[0-9A-Za-z]/.test(char);
}

/**
 * Card numbers: within each run of digit groups (13 to 19 digits, unbroken or in card layout), every stretch of whole groups holding 13 to 19
 * digits that passes the issuer and Luhn checks. A stretch stops at 19 digits, so each group starts
 * at most a handful of bounded checks: linear in the run.
 */
function detectPaymentCards(text: string, hits: ClassificationDetectorHit[]): void {
  for (const match of text.matchAll(DIGIT_RUN)) {
    const runStart = match.index;
    // Each group with the separator before it (none for the run's first).
    const groups: Array<{ start: number; end: number; separator: string }> = [];
    const run = match[0];
    let groupStart = 0;
    for (let index = 0; index <= run.length; index += 1) {
      if (index === run.length || CARD_SEPARATOR.test(run[index])) {
        groups.push({ start: runStart + groupStart, end: runStart + index, separator: groupStart === 0 ? "" : run[groupStart - 1] });
        groupStart = index + 1;
      }
    }
    // A run glued to a letter ("4111…1111x") ends in a word, not a number: drop that last group.
    if (isAlnum(text[runStart + run.length])) groups.pop();
    for (let first = 0; first < groups.length; first += 1) {
      let digits = "";
      // A separated number is written the way cards are (4-4-4-4, 4-6-5, 4-6-4, 4-4-4-4-3): a first
      // group of four, later groups of three to six, one separator throughout. Rows of numbers
      // (prices, counts, columns) rarely fit that.
      const firstLength = groups[first].end - groups[first].start;
      for (let last = first; last < groups.length; last += 1) {
        if (last > first) {
          const length = groups[last].end - groups[last].start;
          if (firstLength !== 4 || length < 3 || length > 6) break;
          if (last > first + 1 && groups[last].separator !== groups[first + 1].separator) break;
        }
        digits += text.slice(groups[last].start, groups[last].end);
        if (digits.length > CARD_MAX_DIGITS) break;
        if (digits.length >= CARD_MIN_DIGITS && cardIssuerMatches(digits) && luhnValid(digits)) {
          hits.push({ category: "payment_card", start: groups[first].start, end: groups[last].end });
        }
      }
    }
  }
}

/**
 * US social security numbers, ddd-dd-dddd, minus what the SSA never issues: area 000, 666 and
 * 900–999, group 00, serial 0000, and the numbers published as examples (078-05-1120, 219-09-9999,
 * 123-45-6789).
 */
function detectSsns(text: string, hits: ClassificationDetectorHit[]): void {
  for (const match of text.matchAll(SSN)) {
    const [whole, area, group, serial] = match;
    const areaNumber = Number(area);
    if (areaNumber === 0 || areaNumber === 666 || areaNumber >= 900) continue;
    if (group === "00" || serial === "0000") continue;
    if (whole === "078-05-1120" || whole === "219-09-9999" || whole === "123-45-6789") continue;
    hits.push({ category: "us_ssn", start: match.index, end: match.index + whole.length });
  }
}

/** IBAN length by country (the SWIFT IBAN registry). A country not listed is not detected. */
const IBAN_LENGTHS: Readonly<Record<string, number>> = Object.freeze({
  AD: 24, AE: 23, AL: 28, AT: 20, AZ: 28, BA: 20, BE: 16, BG: 22, BH: 22, BI: 27, BR: 29, BY: 28,
  CH: 21, CR: 22, CY: 28, CZ: 24, DE: 22, DJ: 27, DK: 18, DO: 28, EE: 20, EG: 29, ES: 24, FI: 18,
  FK: 18, FO: 18, FR: 27, GB: 22, GE: 22, GI: 23, GL: 18, GR: 27, GT: 28, HR: 21, HU: 28, IE: 22,
  IL: 23, IQ: 23, IS: 26, IT: 27, JO: 30, KW: 30, KZ: 20, LB: 28, LC: 32, LI: 21, LT: 20, LU: 20,
  LV: 21, LY: 25, MC: 27, MD: 24, ME: 22, MK: 19, MN: 20, MR: 27, MT: 31, MU: 30, NI: 28, NL: 18,
  NO: 15, OM: 23, PK: 24, PL: 28, PS: 29, PT: 25, QA: 29, RO: 24, RS: 22, RU: 33, SA: 24, SC: 31,
  SD: 18, SE: 24, SI: 19, SK: 24, SM: 27, SO: 23, ST: 25, SV: 28, TL: 23, TN: 24, TR: 26, UA: 29,
  VA: 22, VG: 24, XK: 20, YE: 30,
});

/** The ISO 7064 mod-97 check over an IBAN with no spaces, upper case. */
export function ibanChecksumValid(iban: string): boolean {
  const rearranged = iban.slice(4) + iban.slice(0, 4);
  let remainder = 0;
  for (const char of rearranged) {
    const code = char.charCodeAt(0);
    if (code >= 48 && code <= 57) remainder = (remainder * 10 + (code - 48)) % 97;
    else if (code >= 65 && code <= 90) remainder = (remainder * 100 + (code - 55)) % 97;
    else return false;
  }
  return remainder === 1;
}

/**
 * IBANs, in either case, with or without single spaces between characters (the usual groups of four): the country
 * code, two check digits, then exactly the country's length in letters and digits, then no further
 * letter or digit, and the mod-97 check. Each start reads at most 34 characters plus spaces.
 */
function detectIbans(text: string, hits: ClassificationDetectorHit[]): void {
  for (const match of text.matchAll(IBAN_START)) {
    const length = IBAN_LENGTHS[match[1].toUpperCase()];
    if (!length) continue;
    let compact = match[0].toUpperCase();
    let index = match.index + match[0].length;
    while (compact.length < length && index < text.length) {
      const char = text[index];
      if (isAlnum(char)) {
        compact += char.toUpperCase();
        index += 1;
      } else if ((char === " " || char === "\u00a0") && isAlnum(text[index + 1])) {
        index += 1;
      } else {
        break;
      }
    }
    if (compact.length !== length || isAlnum(text[index])) continue;
    if (!ibanChecksumValid(compact)) continue;
    hits.push({ category: "iban", start: match.index, end: index });
  }
}

/** Overlapping or touching spans of one category become one, so a span is masked once. */
function mergeHits(hits: ClassificationDetectorHit[]): ClassificationDetectorHit[] {
  const sorted = [...hits].sort((a, b) => a.start - b.start || b.end - a.end);
  const out: ClassificationDetectorHit[] = [];
  const open = new Map<ClassificationDetectorCategory, ClassificationDetectorHit>();
  for (const hit of sorted) {
    const current = open.get(hit.category);
    if (current && hit.start <= current.end) {
      current.end = Math.max(current.end, hit.end);
      continue;
    }
    const copy = { ...hit };
    open.set(hit.category, copy);
    out.push(copy);
  }
  return out.sort((a, b) => a.start - b.start || b.end - a.end);
}

/**
 * Deterministic detectors (§2.5): where recognisable classified shapes occur in `text`, sorted by
 * start. `credential` reuses the `redactSecrets` patterns; `payment_card` is 13 to 19 digits with
 * optional single separators that pass an issuer prefix and the Luhn check; `us_ssn` is
 * ddd-dd-dddd minus the ranges never issued; `iban` is the country's length and the mod-97 check.
 * A clean scan proves nothing: detectors find shapes, not meaning.
 */
export function detectClassified(text: string, options: DetectClassifiedOptions = {}): ClassificationDetectorHit[] {
  const on = (category: ClassificationDetectorCategory) => options.categories?.[category] !== false;
  const hits: ClassificationDetectorHit[] = [];
  if (on("credential")) {
    for (const span of findSecretSpans(text)) hits.push({ category: "credential", start: span.start, end: span.end });
  }
  if (on("payment_card")) detectPaymentCards(text, hits);
  if (on("us_ssn")) detectSsns(text, hits);
  if (on("iban")) detectIbans(text, hits);
  return mergeHits(hits);
}

/** The categories a policy runs: those not turned off in `classification.detectors`. */
export function policyDetectorOptions(policy: ClassificationPolicy): DetectClassifiedOptions {
  const categories: Partial<Record<ClassificationDetectorCategory, boolean>> = {};
  for (const category of CLASSIFICATION_DETECTOR_CATEGORIES) categories[category] = policy.detectors[category].enabled;
  return { categories };
}

/**
 * The level detector hits raise content to under a policy: the highest mapped level among the hits
 * of enabled categories, or undefined when there are none. Detectors never lower a level.
 */
export function detectedLevel(policy: ClassificationPolicy, hits: readonly ClassificationDetectorHit[]): string | undefined {
  let best = -1;
  for (const hit of hits) {
    const detector = policy.detectors[hit.category];
    if (!detector?.enabled) continue;
    best = Math.max(best, levelRank(policy.order, detector.level));
  }
  return best < 0 ? undefined : policy.order.levels[best].id;
}

const MASKS: Record<ClassificationDetectorCategory, string> = {
  credential: "[credential]",
  payment_card: "[payment card]",
  us_ssn: "[social security number]",
  iban: "[bank account number]",
};

/** `text` with each hit's span replaced by its category ("[payment card]"), for tool output (§2.5). */
export function maskDetectorHits(text: string, hits: readonly ClassificationDetectorHit[]): string {
  const sorted = [...hits].sort((a, b) => a.start - b.start || b.end - a.end);
  let out = "";
  let cursor = 0;
  for (const hit of sorted) {
    if (hit.end <= cursor) continue;
    out += text.slice(cursor, Math.max(cursor, hit.start)) + MASKS[hit.category];
    cursor = hit.end;
  }
  return out + text.slice(cursor);
}
