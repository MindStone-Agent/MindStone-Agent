/**
 * The day a memory note's stated date or period ends, found by code (#199 part 2), for a Definition where code, not the
 * decision model, does this date arithmetic. Measurement only: nothing in the product calls it yet.
 *
 * The labeling rules it follows: "stale: the note's truth is tied to an explicit date, or to a period resolvable from
 * its written date ("this week" is the week of the written day, "Friday" the first Friday on or after it; weeks start
 * on Monday, and "next Friday" is the first Friday after the written day's week), that ends before today. none: ... a
 * recurring date (a birthday, an anniversary, a weekly meeting); a past event kept as history; ...".
 *
 * One rule: an end exists only where an end marker is followed directly by a date token, in a clause with no start word
 * and no recurrence. It reads fewer ends than the labeling rules state; a missed end can only cost a finding.
 * - The end markers: until, till, through, by (so "due by"), no later than, due on, ends or ending (on), expires or
 *   expiring (on); a range, "from" a date token, then "to", "until", "till" or "through" a date token, which is the
 *   end; and a range from a bare day, "from 11 to 13 March 2026": "to" or "until" a day and its month (with or without
 *   a year), the left day smaller than the right one.
 * - The date tokens: an explicit date ("3 March 2026", "the 3rd of March", "March 3, 2026"; a date without a year is the
 *   first such date on or after the written day), today, tomorrow, this week and next week (the Sunday that ends the
 *   written day's week, or the week after; weeks start on Monday), this month and next month (the last day of the
 *   written day's month, or of the month after), "the end of the month", "the end of this month" and "the end of next
 *   month" (that month's last day), a weekday (the first such day on or after the written day), and "next Friday"
 *   (that weekday in the week after the written day's week).
 * - The token must end where it stands: the end of the clause, a punctuation mark, or a word that doesn't start with a
 *   capital letter may follow it. A possessive or a capitalized word right after it ("by Monday's talk", "until this
 *   month's end", "hired by Monday Consulting", "ends on Friday Street") is no date, and so is one followed by a date
 *   of its own or a shift ("Friday 13 March", "Friday, 19 June", "Friday the 19th", "Friday week", "Monday next", "3
 *   March next year"): the fuller date isn't read.
 * - A clause is a sentence, or the part of one between semicolons. Any start word anywhere in it (START_WORDS, or
 *   "from" a date token that no range end follows) means no end, and so does any recurrence in it.
 * Month and weekday names count only capitalized ("march 10 miles" is not a date). When several ends are found, the
 * latest is the end, so an early match can't make a note look passed.
 *
 * What gives no end:
 * - a date token with no end marker right before it ("on Friday", "on 3 March 2026", "booked for 7 January", "closed
 *   this month", "back tomorrow"), so an end stated only as an event's date, or as a bare period, is not read;
 * - a duration ("for the next ten days", "for 3 days");
 * - a marker followed by anything but a date token ("until the end of the week", "due on payday", "until further
 *   notice"), and a range from a bare day that breaks its bounds ("from 9 to 5", "from 28 to 3 March");
 * - "to" with no "from" date token before it ("moved to 3 March");
 * - any clause with a start word ("starting", "as of", "since", "after", "from tomorrow", ...) or a recurrence (every,
 *   each, weekly, monthly, daily, yearly, annually, fortnightly, "per week" and the like, a plural weekday ("on
 *   Fridays"), two or more weekday names ("Monday and Thursday"), or a weekday after first, second, third, fourth or
 *   last);
 * - anything else outside the grammar (a numeric date such as 3/4, a month or a year alone, a clock time).
 */
import { isConsolidationDay } from "./consolidation-decision.js";

/** An end found in a note: the day (YYYY-MM-DD) and the words it was read from. */
export type StatedEnd = { day: string; words: string };

const MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"] as const;
/** Monday first: a weekday's place is its offset from the start of the week. */
const WEEKDAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"] as const;

const MONTH = MONTHS.join("|");
const WEEKDAY = WEEKDAYS.join("|");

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

/** The end markers: each must stand directly before a date token. */
const END_MARKER = /\b(?:[Uu]ntil|[Tt]ill|[Tt]hrough|[Bb]y|[Nn]o later than|[Dd]ue on|[Ee]nds?(?: on)?|[Ee]nding(?: on)?|[Ee]xpires?(?: on)?|[Ee]xpiring(?: on)?)\s+/g;
/** A range's start: "from", then a date token, then one of these, then the date token that ends it. */
const RANGE_FROM = /\b[Ff]rom\s+/g;
const RANGE_TO = /^\s+(?:to|until|till|through)\s+/;
/** The start words: any of them anywhere in a clause means no end ("from" a date token is one too, see `startsIn`). */
const START_WORDS = /\b(?:starting|starts|started|beginning|begins|began|since|after|as\s+of|effective|onwards?|from\s+now\s+on)\b/i;

type DateToken = [RegExp, (m: RegExpExecArray, written: string) => string | undefined];
/** A day and its month, with or without a year ("3 March 2026", "the 3rd of March"). */
const DAY_MONTH = new RegExp(`^(?:the\\s+)?(\\d{1,2})(?:st|nd|rd|th)?(?:\\s+of)?\\s+(${MONTH})\\b(?:,?\\s+(\\d{4})\\b)?`);
/** "the end of the month", "the end of this month" and "the end of next month": that month's last day. */
const END_OF_MONTH_TOKENS: DateToken[] = [
  [/^the\s+end\s+of\s+(?:the|this)\s+month\b/, (_m, written) => monthEnd(written)],
  [/^the\s+end\s+of\s+next\s+month\b/, (_m, written) => monthEnd(addDays(monthEnd(written), 1))],
];
/** "next Friday": that weekday in the week after the written day's week (the later reading). */
const NEXT_WEEKDAY_TOKENS: DateToken[] = [
  [new RegExp(`^next\\s+(${WEEKDAY})\\b`), (m, written) => addDays(weekStart(written), 7 + weekdayNumber(m[1]!))],
];
/** The date tokens, each read from the start of the text after a marker. */
const DATE_TOKENS: DateToken[] = [
  [DAY_MONTH, (m, written) => (m[3] ? realDay(Number(m[3]), monthNumber(m[2]!), Number(m[1])) : forwardDate(written, monthNumber(m[2]!), Number(m[1])))],
  [new RegExp(`^(${MONTH})\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b(?:,\\s*(\\d{4})\\b)?`), (m, written) => (m[3] ? realDay(Number(m[3]), monthNumber(m[1]!), Number(m[2])) : forwardDate(written, monthNumber(m[1]!), Number(m[2])))],
  ...END_OF_MONTH_TOKENS,
  ...NEXT_WEEKDAY_TOKENS,
  [/^today\b/, (_m, written) => written],
  [/^tomorrow\b/, (_m, written) => addDays(written, 1)],
  [/^this\s+week\b/, (_m, written) => addDays(weekStart(written), 6)],
  [/^next\s+week\b/, (_m, written) => addDays(weekStart(written), 13)],
  [/^this\s+month\b/, (_m, written) => monthEnd(written)],
  [/^next\s+month\b/, (_m, written) => monthEnd(addDays(monthEnd(written), 1))],
  [new RegExp(`^(${WEEKDAY})\\b`), (m, written) => {
    const target = weekdayNumber(m[1]!);
    return addDays(written, (target - weekdayOf(written) + 7) % 7);
  }],
];
/**
 * Where a date token must end: the end of the clause, a punctuation mark, or a space and then anything but a capital
 * letter. A possessive ("Monday's") or a capitalized word ("Monday Consulting") right after it is no date.
 */
const TOKEN_ENDS = /^(?:\s*$|[,.;:!?)\]]|\s+(?!\p{Lu})\S)/u;
/**
 * What may not follow a date token, because it names another day: a date of its own ("Friday 13 March", "Friday, 19
 * June", "Friday the 19th") or a shift ("Friday week", "Friday fortnight", "Monday next", "3 March next year"). Such a
 * token is no date, so it gives no end.
 */
const TOKEN_SHIFTED = new RegExp(`^,?\\s+(?:the\\s+)?(?:\\d|(?:${MONTH})\\b|week\\b|fortnight\\b|next\\b|after\\s+next\\b)`);

/** The date token at the start of `text`, when one stands there whole: its day and words. */
function dateToken(text: string, written: string): { day: string; words: string } | undefined {
  for (const [pattern, read] of DATE_TOKENS) {
    const m = pattern.exec(text);
    if (!m) continue;
    if (!TOKEN_ENDS.test(text.slice(m[0].length))) return undefined;
    if (TOKEN_SHIFTED.test(text.slice(m[0].length))) return undefined;
    const day = read(m, written);
    return day ? { day, words: m[0] } : undefined;
  }
  return undefined;
}

/** A clause that marks a recurrence: no end is read from it. */
function recurring(clause: string): boolean {
  if (/\b(?:[Ee]very|[Ee]ach|[Ww]eekly|[Mm]onthly|[Dd]aily|[Yy]early|[Aa]nnually|[Ff]ortnightly|per\s+(?:day|week|month|year))\b/.test(clause)) return true;
  if (new RegExp(`\\b(?:${WEEKDAY})s\\b`).test(clause)) return true;
  if (new RegExp(`\\b(?:first|second|third|fourth|last)\\s+(?:${WEEKDAY})\\b`, "i").test(clause)) return true;
  const names = new Set(clause.match(new RegExp(`\\b(?:${WEEKDAY})\\b`, "g")) ?? []);
  return names.size >= 2;
}

/** The range ends in a clause: "from" a date token, a range word, then the date token that ends it. */
function rangeEnds(clause: string, written: string): StatedEnd[] {
  const ends: StatedEnd[] = [];
  for (const from of clause.matchAll(RANGE_FROM)) {
    const after = clause.slice((from.index ?? 0) + from[0].length);
    const start = DATE_TOKENS.map(([pattern]) => pattern.exec(after)).find(Boolean);
    const to = start ? RANGE_TO.exec(after.slice(start[0].length)) : null;
    if (!start || !to) continue;
    const end = dateToken(after.slice(start[0].length + to[0].length), written);
    if (end) ends.push({ day: end.day, words: `${from[0]}${start[0]}${to[0]}${end.words}` });
  }
  return ends;
}

/**
 * A range from a bare day: "from 11 to 13 March 2026". The end is the right side, a day and its month (with or without
 * a year) that ends where it stands; the left day must be smaller than the right one ("from 28 to 3 March" is none).
 */
const DAY_RANGE = /\b[Ff]rom\s+(?:the\s+)?(\d{1,2})(?:st|nd|rd|th)?\s+(?:to|until)\s+/g;
function dayRangeEnds(clause: string, written: string): StatedEnd[] {
  const ends: StatedEnd[] = [];
  for (const from of clause.matchAll(DAY_RANGE)) {
    const after = clause.slice((from.index ?? 0) + from[0].length);
    const right = DAY_MONTH.exec(after);
    if (!right || Number(from[1]) >= Number(right[1])) continue;
    const end = dateToken(after, written);
    if (end) ends.push({ day: end.day, words: `${from[0]}${end.words}` });
  }
  return ends;
}

/** Whether a clause holds a start: a start word anywhere, or "from" a date token that is no range's start. */
function startsIn(clause: string): boolean {
  if (START_WORDS.test(clause)) return true;
  for (const from of clause.matchAll(RANGE_FROM)) {
    const after = clause.slice((from.index ?? 0) + from[0].length);
    const start = DATE_TOKENS.map(([pattern]) => pattern.exec(after)).find(Boolean);
    if (start && !RANGE_TO.test(after.slice(start[0].length))) return true;
  }
  return false;
}

/** Every end the grammar finds in `text` against `written`, in the order found. */
export function statedEnds(text: string, written: string): StatedEnd[] {
  if (typeof text !== "string" || !isConsolidationDay(written)) return [];
  const found: StatedEnd[] = [];
  // One clause at a time (a point followed by a space or the end: "2.5" and "9:30" stay whole).
  for (const clause of text.split(/(?<=[.;!?])\s+/)) {
    if (startsIn(clause)) continue;
    if (recurring(clause)) continue;
    for (const marker of clause.matchAll(END_MARKER)) {
      const end = dateToken(clause.slice((marker.index ?? 0) + marker[0].length), written);
      if (end) found.push({ day: end.day, words: `${marker[0]}${end.words}` });
    }
    found.push(...rangeEnds(clause, written));
    found.push(...dayRangeEnds(clause, written));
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
