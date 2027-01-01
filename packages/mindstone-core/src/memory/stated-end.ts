/**
 * The day a memory note's stated date or period ends, found by code (#199 part 2), for a Definition where code, not the
 * decision model, does this date arithmetic. Measurement only: nothing in the product calls it yet.
 *
 * The labeling rules it follows: "stale: the note's truth is tied to an explicit date, or to a period resolvable from
 * its written date ("this week" is the week of the written day, "Friday" the first Friday on or after it; weeks start
 * on Monday, and "next Friday" is the first Friday after the written day's week), that ends before today. none: ... a
 * recurring date (a birthday, an anniversary, a weekly meeting); a past event kept as history; ...".
 *
 * It is a closed grammar: an end comes only from an explicit end marker, and everything else gives no end.
 * - An end marker directly before a date or weekday: until, till, through, by, no later than, due on, ends or ending
 *   (on), expires or expiring (on). What may follow it: an explicit date ("3 March 2026", "the 3rd March", "March 3, 2026";
 *   a date without a year is the first such date on or after the written day), a weekday ("Friday": the first Friday on
 *   or after the written day), "next Friday" (the first Friday after the written day's week), "today", "tomorrow", or
 *   "the end of the month".
 * - A duration: "for the next N days, weeks or months", or "for N days, weeks or months" (N in digits or a number word up
 *   to twelve): the written day plus N days, 7N days, or N months (the same day of the month, or the month's last day
 *   when that day doesn't exist).
 * - A range: "from" a date, a weekday or a day of the month, then "to" or "until" a date or weekday, which is the end
 *   ("from 30 May to 3 June 2026", "from 8 to 15 June 2026"). "to" with no "from" ("moved to 3 March") is no range.
 * - "tomorrow", "this week" (the Sunday of the written day's week, weeks starting on Monday) and "this month" (its
 *   last day), the relative periods.
 * Month and weekday names count only capitalized ("march 10 miles" is not a date). When several ends are found, the
 * latest is the end, so an early match can't make a note look passed.
 *
 * What gives no end, so it can only cost a finding, never make one:
 * - a date or weekday with no end marker ("on Friday", "Friday", "on 3 March 2026", "starting Monday", "as of ...",
 *   "since ...", "after ...", "from ..." with no "to"), so an end stated only as an event's date ("the appointment is
 *   on 22 April 2026") is not read;
 * - any sentence that marks a recurrence: every, each, weekly, monthly, daily, yearly, annually, fortnightly, "per week"
 *   and the like, a plural weekday ("on Fridays"), two or more weekday names ("Monday and Thursday"), or a weekday after
 *   first, second, third, fourth or last;
 * - anything outside the grammar (a numeric date such as 3/4, a month or a year alone, a clock time, "next week").
 */
import { isConsolidationDay } from "./consolidation-decision.js";

/** An end found in a note: the day (YYYY-MM-DD) and the words it was read from. */
export type StatedEnd = { day: string; words: string };

const MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"] as const;
/** Monday first: a weekday's place is its offset from the start of the week. */
const WEEKDAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"] as const;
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

const monthNumber = (name: string) => MONTHS.indexOf(name as (typeof MONTHS)[number]) + 1;
const weekdayNumber = (name: string) => WEEKDAYS.indexOf(name as (typeof WEEKDAYS)[number]);
const countOf = (word: string): number | undefined => (/^\d+$/.test(word) ? Number(word) : NUMBER_WORDS[word]);

/** The end markers: each must stand directly before what it ends. */
const END_MARKER = /\b(?:[Uu]ntil|[Tt]ill|[Tt]hrough|[Bb]y|[Nn]o later than|[Dd]ue on|[Ee]nds?(?: on)?|[Ee]nding(?: on)?|[Ee]xpires?(?: on)?|[Ee]xpiring(?: on)?)\s+/g;
/**
 * A range: "from" a date, a weekday or a day of the month, then "to" or "until"; its end is the date or weekday after
 * that ("from 30 May to 3 June 2026", "from 8 to 15 June 2026"). "to" with no "from" before it is no range.
 */
const RANGE_START = new RegExp(`\\b[Ff]rom\\s+(?:(?:the\\s+)?\\d{1,2}(?:st|nd|rd|th)?(?:\\s+(?:of\\s+)?(?:${MONTH}))?(?:,?\\s+\\d{4})?|(?:${MONTH})\\s+\\d{1,2}(?:st|nd|rd|th)?(?:,\\s*\\d{4})?|(?:${WEEKDAY}))\\s+(?:to|until)\\s+`, "g");
/** What a marker can end on, each read from the start of the text after the marker. */
const TARGETS: Array<[RegExp, (m: RegExpExecArray, written: string) => string | undefined]> = [
  [new RegExp(`^(?:the\\s+)?(\\d{1,2})(?:st|nd|rd|th)?(?:\\s+of)?\\s+(${MONTH})\\b(?:,?\\s+(\\d{4})\\b)?`), (m, written) => (m[3] ? realDay(Number(m[3]), monthNumber(m[2]!), Number(m[1])) : forwardDate(written, monthNumber(m[2]!), Number(m[1])))],
  [new RegExp(`^(${MONTH})\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b(?:,\\s*(\\d{4})\\b)?`), (m, written) => (m[3] ? realDay(Number(m[3]), monthNumber(m[1]!), Number(m[2])) : forwardDate(written, monthNumber(m[1]!), Number(m[2])))],
  [new RegExp(`^next\\s+(${WEEKDAY})\\b`), (m, written) => addDays(weekStart(written), 7 + weekdayNumber(m[1]!))],
  [new RegExp(`^(${WEEKDAY})\\b`), (m, written) => {
    const target = weekdayNumber(m[1]!);
    return addDays(written, (target - weekdayOf(written) + 7) % 7);
  }],
  [/^tomorrow\b/, (_m, written) => addDays(written, 1)],
  [/^today\b/, (_m, written) => written],
  [/^the\s+end\s+of\s+(?:the|this)\s+month\b/, (_m, written) => monthEnd(written)],
];
const DURATION = new RegExp(`\\b[Ff]or\\s+(?:the\\s+next\\s+)?(${COUNT})\\s+(day|week|month)s?\\b`, "g");
const BARE_PERIODS: Array<[RegExp, (written: string) => string]> = [
  [/\btomorrow\b/g, (written) => addDays(written, 1)],
  [/\bthis week\b/g, (written) => addDays(weekStart(written), 6)],
  [/\bthis month\b/g, (written) => monthEnd(written)],
];
/** What a range can end on: a date or a weekday (the first four TARGETS), never today, tomorrow or a month's end. */
const RANGE_TARGETS = TARGETS.slice(0, 4);

/** A sentence that marks a recurrence: no end is read from it. */
function recurring(sentence: string): boolean {
  if (/\b(?:[Ee]very|[Ee]ach|[Ww]eekly|[Mm]onthly|[Dd]aily|[Yy]early|[Aa]nnually|[Ff]ortnightly|per\s+(?:day|week|month|year))\b/.test(sentence)) return true;
  if (new RegExp(`\\b(?:${WEEKDAY})s\\b`).test(sentence)) return true;
  if (new RegExp(`\\b(?:first|second|third|fourth|last)\\s+(?:${WEEKDAY})\\b`, "i").test(sentence)) return true;
  const names = new Set(sentence.match(new RegExp(`\\b(?:${WEEKDAY})\\b`, "g")) ?? []);
  return names.size >= 2;
}

/** Every end the grammar finds in `text` against `written`, in the order found. */
export function statedEnds(text: string, written: string): StatedEnd[] {
  if (typeof text !== "string" || !isConsolidationDay(written)) return [];
  const found: StatedEnd[] = [];
  // One sentence at a time (a point followed by a space or the end: "2.5" and "9:30" stay whole).
  for (const sentence of text.split(/(?<=[.;!?])\s+/)) {
    if (recurring(sentence)) continue;
    for (const marker of sentence.matchAll(END_MARKER)) {
      const after = sentence.slice((marker.index ?? 0) + marker[0].length);
      for (const [pattern, read] of TARGETS) {
        const m = pattern.exec(after);
        if (!m) continue;
        const day = read(m, written);
        if (day) found.push({ day, words: `${marker[0]}${m[0]}` });
        break;
      }
    }
    for (const range of sentence.matchAll(RANGE_START)) {
      const after = sentence.slice((range.index ?? 0) + range[0].length);
      for (const [pattern, read] of RANGE_TARGETS) {
        const m = pattern.exec(after);
        if (!m) continue;
        const day = read(m, written);
        if (day) found.push({ day, words: `${range[0]}${m[0]}` });
        break;
      }
    }
    for (const m of sentence.matchAll(DURATION)) {
      const n = countOf(m[1]!);
      if (n === undefined || !Number.isInteger(n) || n < 1) continue;
      const unit = m[2]!;
      const day = unit === "day" ? addDays(written, n) : unit === "week" ? addDays(written, 7 * n) : addMonths(written, n);
      if (day) found.push({ day, words: m[0] });
    }
    for (const [pattern, read] of BARE_PERIODS) for (const m of sentence.matchAll(pattern)) found.push({ day: read(written), words: m[0] });
  }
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
