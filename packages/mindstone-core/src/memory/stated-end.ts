/**
 * The day a memory note's stated date or period ends, found by code (#199 part 2): a closed grammar that resolves the
 * date expressions the stale labeling rules define, against the day the note was written. Measurement only: nothing
 * in the product calls it yet. A decision model is never asked to do this date arithmetic.
 *
 * The labeling rules it follows: "stale: the note's truth is tied to an explicit date, or to a period resolvable from
 * its written date ("this week" is the week of the written day, "Friday" the first Friday on or after it; weeks start
 * on Monday, and "next Friday" is the first Friday after the written day's week), that ends before today. none: ... a
 * recurring date (a birthday, an anniversary, a weekly meeting); a past event kept as history; ...".
 *
 * What resolves to an end day:
 * - an explicit date, "3 March 2026" or "March 3, 2026"; a date without a year is the first such date on or after the
 *   written day (a range, "from 30 May to 3 June 2026", ends on its later date);
 * - "today" (the written day) and "tomorrow" (the day after);
 * - "this week": the Sunday of the written day's week, weeks starting on Monday;
 * - "this month" and "the end of the month": the last day of the written day's month;
 * - a weekday, "Friday": the first Friday on or after the written day; "next Friday": the first Friday after the
 *   written day's week;
 * - "next N days", "next N weeks", "next N months" (N in digits or a number word up to twelve): the written day plus N
 *   days, 7N days, or N months (the same day of the month, or the month's last day when that day doesn't exist).
 * When several ends are found, the latest is the end, so an early match can't make a note look passed.
 *
 * What gives no end (each can only cost a finding, never make one): anything outside the grammar (a numeric date such
 * as 3/4, a month or a year alone, a clock time, "next week", "the coming ten days"); a date or weekday after "every" or
 * "each"; a weekday after "first", "second", "third", "fourth" or "last", or before "of every" or "of each"; a date
 * after "since", "from", "after" or "starting" (a start, not an end).
 */
import { isConsolidationDay } from "./consolidation-decision.js";

/** An end found in a note: the day (YYYY-MM-DD) and the words it was read from. */
export type StatedEnd = { day: string; words: string };

const MONTHS = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"] as const;
/** Monday first: a weekday's place is its offset from the start of the week. */
const WEEKDAYS = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"] as const;
const NUMBER_WORDS: Record<string, number> = { one: 1, two: 2, three: 3, four: 4, five: 5, six: 6, seven: 7, eight: 8, nine: 9, ten: 10, eleven: 11, twelve: 12 };

const MONTH = MONTHS.join("|");
const WEEKDAY = WEEKDAYS.join("|");
const COUNT = `\\d{1,3}|${Object.keys(NUMBER_WORDS).join("|")}`;

const DAY_MS = 86_400_000;
const pad = (n: number) => String(n).padStart(2, "0");
const partsOf = (day: string) => day.split("-").map(Number) as [number, number, number];
const msOf = (day: string) => {
  const [y, m, d] = partsOf(day);
  return Date.UTC(y, m - 1, d);
};
const dayOf = (ms: number) => new Date(ms).toISOString().slice(0, 10);
const addDays = (day: string, n: number) => dayOf(msOf(day) + n * DAY_MS);
/** A real calendar day, or undefined (31 February is not one). */
const realDay = (y: number, m: number, d: number): string | undefined => {
  const day = `${String(y).padStart(4, "0")}-${pad(m)}-${pad(d)}`;
  return isConsolidationDay(day) ? day : undefined;
};
const daysInMonth = (y: number, m: number) => new Date(Date.UTC(y, m, 0)).getUTCDate();
/** The day's place in its week, Monday 0 to Sunday 6 (weeks start on Monday). */
const weekdayOf = (day: string) => (new Date(msOf(day)).getUTCDay() + 6) % 7;
/** The Monday that starts the written day's week. */
const weekStart = (day: string) => addDays(day, -weekdayOf(day));
const monthEnd = (day: string) => {
  const [y, m] = partsOf(day);
  return realDay(y, m, daysInMonth(y, m))!;
};
const addMonths = (day: string, n: number) => {
  const [y, m, d] = partsOf(day);
  const total = m - 1 + n;
  const year = y + Math.floor(total / 12);
  const month = (total % 12) + 1;
  return realDay(year, month, Math.min(d, daysInMonth(year, month)));
};

/** A date written without its year: the first such date on or after the written day. */
function forwardDate(written: string, month: number, date: number): string | undefined {
  const [year] = partsOf(written);
  const same = realDay(year, month, date);
  if (!same) return undefined;
  if (same < written) return realDay(year + 1, month, date);
  return same;
}

/** The word just before `index` (lowercase), or "". */
const wordBefore = (text: string, index: number) => /([a-z]+)[^a-z0-9]*$/i.exec(text.slice(0, index))?.[1]?.toLowerCase() ?? "";

/** A date or weekday after these words recurs: "a recurring date" is none. */
const RECURRING_BEFORE = new Set(["every", "each"]);
/** A weekday after these words is one of many ("the first Friday of every month") or a past one ("last Friday"). */
const ORDINAL_BEFORE = new Set(["first", "second", "third", "fourth", "last"]);
/** A date after these words starts something: the rules tie staleness to a period that ends. */
const START_BEFORE = new Set(["since", "from", "after", "starting"]);

const countOf = (word: string): number | undefined => (/^\d+$/.test(word) ? Number(word) : NUMBER_WORDS[word.toLowerCase()]);

/** Every end the grammar finds in `text` against `written`, in the order found. */
export function statedEnds(text: string, written: string): StatedEnd[] {
  if (typeof text !== "string" || !isConsolidationDay(written)) return [];
  const found: StatedEnd[] = [];
  const each = (pattern: RegExp, read: (m: RegExpExecArray) => string | undefined) => {
    for (const m of text.matchAll(pattern)) {
      const day = read(m as RegExpExecArray);
      if (day) found.push({ day, words: m[0] });
    }
  };
  const dateGuarded = (m: RegExpExecArray) => {
    const before = wordBefore(text, m.index);
    return RECURRING_BEFORE.has(before) || START_BEFORE.has(before);
  };
  const dated = (m: RegExpExecArray, month: number, date: number, year: string | undefined) => {
    if (dateGuarded(m)) return undefined;
    return year ? realDay(Number(year), month, date) : forwardDate(written, month, date);
  };
  // "3 March 2026", "3rd March", "3 March, 2026".
  each(new RegExp(`\\b(\\d{1,2})(?:st|nd|rd|th)?\\s+(${MONTH})\\b(?:,?\\s+(\\d{4})\\b)?`, "gi"), (m) => dated(m, MONTHS.indexOf(m[2]!.toLowerCase() as (typeof MONTHS)[number]) + 1, Number(m[1]), m[3]));
  // "March 3, 2026", "March 3".
  each(new RegExp(`\\b(${MONTH})\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b(?:,\\s*(\\d{4})\\b)?`, "gi"), (m) => dated(m, MONTHS.indexOf(m[1]!.toLowerCase() as (typeof MONTHS)[number]) + 1, Number(m[2]), m[3]));
  each(/\btoday\b/gi, () => written);
  each(/\btomorrow\b/gi, () => addDays(written, 1));
  each(/\bthis week\b/gi, () => addDays(weekStart(written), 6));
  each(/\b(?:this month|the end of (?:the|this) month)\b/gi, () => monthEnd(written));
  // "next Friday": the first Friday after the written day's week.
  each(new RegExp(`\\bnext\\s+(${WEEKDAY})\\b`, "gi"), (m) => addDays(weekStart(written), 7 + WEEKDAYS.indexOf(m[1]!.toLowerCase() as (typeof WEEKDAYS)[number])));
  // "Friday": the first Friday on or after the written day.
  each(new RegExp(`\\b(${WEEKDAY})\\b`, "gi"), (m) => {
    const before = wordBefore(text, m.index);
    if (before === "next" || RECURRING_BEFORE.has(before) || ORDINAL_BEFORE.has(before)) return undefined;
    if (/^\s+of\s+(?:every|each)\b/i.test(text.slice(m.index + m[0].length))) return undefined;
    const target = WEEKDAYS.indexOf(m[1]!.toLowerCase() as (typeof WEEKDAYS)[number]);
    return addDays(written, (target - weekdayOf(written) + 7) % 7);
  });
  // "next ten days", "next 3 weeks", "next two months".
  each(new RegExp(`\\bnext\\s+(${COUNT})\\s+(day|week|month)s?\\b`, "gi"), (m) => {
    const n = countOf(m[1]!);
    if (n === undefined || !Number.isInteger(n) || n < 1) return undefined;
    const unit = m[2]!.toLowerCase();
    return unit === "day" ? addDays(written, n) : unit === "week" ? addDays(written, 7 * n) : addMonths(written, n);
  });
  return found;
}

/**
 * The note's stated end against the day it was written: the latest end the grammar finds, or undefined when it finds
 * none (or `written` isn't a real day).
 */
export function statedEnd(text: string, written: string): StatedEnd | undefined {
  let best: StatedEnd | undefined;
  for (const end of statedEnds(text, written)) if (!best || end.day > best.day) best = end;
  return best;
}
