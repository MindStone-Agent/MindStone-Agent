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
 *   expiring (on); and a range, "from" a date token, then "to", "until", "till" or "through" a date token, which is
 *   the end.
 * - The date tokens: an explicit date ("3 March 2026", "the 3rd of March", "March 3, 2026"; a date without a year is the
 *   first such date on or after the written day), today, tomorrow, this week and next week (the Sunday that ends the
 *   written day's week, or the week after; weeks start on Monday), this month and next month (the last day of the
 *   written day's month, or of the month after), and a weekday (the first such day on or after the written day).
 * - The token must end where it stands: at the end of its clause, or at a point, semicolon, colon, question or
 *   exclamation mark, or closing bracket. Anything else right after it (a comma and more, a word, a number, a
 *   possessive: "Friday of next week", "3 March the following year", "until Friday, the owner is away", "by Monday's
 *   talk") may name another day, so the token is no date; and the note gives no end at all, since another candidate
 *   in it could be a day the cut token denies or an earlier one ("by 10 March 2026, not by 3 March 2026"). A point
 *   that starts an ellipsis ("Friday... or") doesn't end a token.
 * - A clause is a sentence, or the part of one between semicolons. Any start word anywhere in it (START_WORDS, or
 *   "from" a date token that no range end follows) means no end from it, and so does any recurrence in it; and when
 *   such a clause holds an end, the note gives none.
 * Month and weekday names count only capitalized ("march 10 miles" is not a date). When several ends are found, the
 * latest is the end, so an early match can't make a note look passed.
 *
 * What gives no end:
 * - a date token with no end marker right before it ("on Friday", "on 3 March 2026", "booked for 7 January", "closed
 *   this month", "back tomorrow"), so an end stated only as an event's date, or as a bare period, is not read;
 * - a duration ("for the next ten days", "for 3 days");
 * - a marker followed by anything but a date token ("until next Friday", "until the end of the month", "due on payday",
 *   "until further notice"), and a range from a bare day ("from 11 to 13 March": "11" alone is no date token);
 * - a date token followed by anything but the clause end or one of those marks ("until 3 March 2026 at 9:30", "until
 *   Friday lunch");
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
/** The date tokens, each read from the start of the text after a marker. */
const DATE_TOKENS: DateToken[] = [
  [DAY_MONTH, (m, written) => (m[3] ? realDay(Number(m[3]), monthNumber(m[2]!), Number(m[1])) : forwardDate(written, monthNumber(m[2]!), Number(m[1])))],
  [new RegExp(`^(${MONTH})\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b(?:,\\s*(\\d{4})\\b)?`), (m, written) => (m[3] ? realDay(Number(m[3]), monthNumber(m[1]!), Number(m[2])) : forwardDate(written, monthNumber(m[1]!), Number(m[2])))],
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
 * Where a date token must end: the end of the clause, or a mark that ends a phrase (a point, a semicolon, a colon, a
 * question or exclamation mark, a closing bracket). Anything else after it, a comma and more, a word or a number, may
 * name another day ("Friday of next week", "the end of the month of May", "13 March the following year"), so the token
 * is no date.
 */
const TOKEN_ENDS = /^(?:\s*$|\.(?!\.)|[;:!?)\]])/u;

/**
 * The date token at the start of `text`, when one stands there whole: its day and words. Null when a token is there
 * but something other than the clause end or a phrase-ending mark follows it (a rejected candidate); undefined when
 * there is no token, or its day isn't a real one.
 */
function dateToken(text: string, written: string): { day: string; words: string } | null | undefined {
  for (const [pattern, read] of DATE_TOKENS) {
    const m = pattern.exec(text);
    if (!m) continue;
    if (!TOKEN_ENDS.test(text.slice(m[0].length))) return null;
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

/**
 * The range ends in a clause: "from" a date token, a range word, then the date token that ends it; and whether a
 * range's end was a rejected candidate.
 */
function rangeEnds(clause: string, written: string): { ends: StatedEnd[]; rejected: boolean } {
  const ends: StatedEnd[] = [];
  let rejected = false;
  for (const from of clause.matchAll(RANGE_FROM)) {
    const after = clause.slice((from.index ?? 0) + from[0].length);
    const start = DATE_TOKENS.map(([pattern]) => pattern.exec(after)).find(Boolean);
    const to = start ? RANGE_TO.exec(after.slice(start[0].length)) : null;
    if (!start || !to) continue;
    const end = dateToken(after.slice(start[0].length + to[0].length), written);
    if (end === null) rejected = true;
    else if (end) ends.push({ day: end.day, words: `${from[0]}${start[0]}${to[0]}${end.words}` });
  }
  return { ends, rejected };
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
    const ends: StatedEnd[] = [];
    let rejected = false;
    for (const marker of clause.matchAll(END_MARKER)) {
      const end = dateToken(clause.slice((marker.index ?? 0) + marker[0].length), written);
      if (end === null) rejected = true;
      else if (end) ends.push({ day: end.day, words: `${marker[0]}${end.words}` });
    }
    const ranges = rangeEnds(clause, written);
    const skipped = startsIn(clause) || recurring(clause);
    // A clause the rule can't read that holds an end (a cut token, or an end in a start or a recurrence) may hold the
    // note's latest end, so an end read elsewhere could be earlier than the one the note states: nothing from the
    // note is read.
    if (rejected || ranges.rejected || (skipped && (ends.length > 0 || ranges.ends.length > 0))) return [];
    if (skipped) continue;
    found.push(...ends, ...ranges.ends);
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
