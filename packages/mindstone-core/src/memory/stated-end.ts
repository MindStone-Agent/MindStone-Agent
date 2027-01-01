/**
 * The day a memory note's stated date or period ends, found by code (#199 part 2), for a Definition where code, not the
 * decision model, does this date arithmetic. Measurement only: nothing in the product calls it yet.
 *
 * The labeling rules it follows: "stale: the note's truth is tied to an explicit date, or to a period resolvable from
 * its written date ("this week" is the week of the written day, "Friday" the first Friday on or after it; weeks start
 * on Monday, and "next Friday" is the first Friday after the written day's week), that ends before today. none: ... a
 * recurring date (a birthday, an anniversary, a weekly meeting); a past event kept as history; ...".
 *
 * One rule: a note gets an end only when its whole text holds exactly one end marker, followed directly by one date
 * token, and nothing else date-like anywhere; every other note gets none. It reads far fewer ends than the labeling
 * rules state; a missed end can only cost a finding.
 * - The end markers: until, till, through, by (so "due by"), no later than, due on, ends or ending (on), expires or
 *   expiring (on).
 * - The date tokens: an explicit date ("3 March 2026", "the 3rd of March", "March 3, 2026"; a date without a year is the
 *   first such date on or after the written day), today, tomorrow, this week and next week (the Sunday that ends the
 *   written day's week, or the week after; weeks start on Monday), this month and next month (the last day of the
 *   written day's month, or of the month after), and a weekday (the first such day on or after the written day).
 * - The token must end where it stands: at the end of the note, or at a point (not the first of an ellipsis),
 *   semicolon, colon, question or exclamation mark, or closing bracket.
 * - Date-like (DATE_LIKE), anywhere in the note other than the one token: a weekday or month name in any case, a year
 *   from 1900 to 2099, a day of the month beside a month name, a numeric date (2026-03-03, 3/3/2026, 3/3, 03.03.26), a
 *   number (digits, a number word up to twelve, "a" or "an") before day(s), week(s), month(s) or year(s), today,
 *   tomorrow, yesterday, tonight, this, next or last week, month or year, and weekend, fortnight, morning, afternoon,
 *   evening or noon.
 * - A start word (START_WORDS) or a recurrence word anywhere in the note means no end.
 * Month and weekday names count as tokens only capitalized ("march 10 miles" is not a date), but as date-like in any
 * case.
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

/** The end markers: a note with an end has exactly one, standing directly before its date token. */
const END_MARKER = /\b(?:[Uu]ntil|[Tt]ill|[Tt]hrough|[Bb]y|[Nn]o later than|[Dd]ue on|[Ee]nds?(?: on)?|[Ee]nding(?: on)?|[Ee]xpires?(?: on)?|[Ee]xpiring(?: on)?)\s+/g;
/** The start words: any of them anywhere in a note means no end. */
const START_WORDS = /\b(?:starting|starts|started|beginning|begins|began|since|after|as\s+of|effective|onwards?|from\s+now\s+on)\b/i;
/** The recurrence words: any of them anywhere in a note means no end. */
const RECURRENCE = /\b(?:every|each|weekly|monthly|daily|yearly|annually|fortnightly|per\s+(?:day|week|month|year))\b/i;

type DateToken = [RegExp, (m: RegExpExecArray, written: string) => string | undefined];
/** The date tokens, each read from the start of the text after the marker. */
const DATE_TOKENS: DateToken[] = [
  [new RegExp(`^(?:the\\s+)?(\\d{1,2})(?:st|nd|rd|th)?(?:\\s+of)?\\s+(${MONTH})\\b(?:,?\\s+(\\d{4})\\b)?`), (m, written) => (m[3] ? realDay(Number(m[3]), monthNumber(m[2]!), Number(m[1])) : forwardDate(written, monthNumber(m[2]!), Number(m[1])))],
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
 * Where a date token must end: the end of the note, or a mark that ends a phrase (a point that doesn't start an
 * ellipsis, a semicolon, a colon, a question or exclamation mark, a closing bracket). Anything else after it, a comma
 * and more, a word or a number, may name another day ("Friday of next week", "13 March the following year"), so the
 * token is no date.
 */
const TOKEN_ENDS = /^(?:\s*$|\.(?!\.)|[;:!?)\]])/u;

/** What is date-like: any of these anywhere in a note, other than its one end token, means no end. */
const NUMBER = "\\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|an?";
const DATE_LIKE: RegExp[] = [
  new RegExp(`\\b(?:${WEEKDAY})s?\\b`, "i"),
  new RegExp(`\\b(?:${MONTH})\\b`, "i"),
  /\b(?:19|20)\d{2}\b/,
  new RegExp(`\\b\\d{1,2}(?:st|nd|rd|th)?\\s+(?:of\\s+)?(?:${MONTH})\\b|\\b(?:${MONTH})\\s+\\d{1,2}\\b`, "i"),
  /\b\d{4}-\d{1,2}-\d{1,2}\b|\b\d{1,2}\/\d{1,2}(?:\/\d{2,4})?\b|\b\d{1,2}\.\d{1,2}\.\d{2,4}\b/,
  new RegExp(`\\b(?:${NUMBER})\\s+(?:day|week|month|year)s?\\b`, "i"),
  /\b(?:today|tomorrow|yesterday|tonight)\b/i,
  /\b(?:this|next|last)\s+(?:week|month|year)\b/i,
  /\b(?:weekends?|fortnights?|mornings?|afternoons?|evenings?|noon)\b/i,
];

/**
 * The note's stated end against the day it was written: the day of its one end token, when the note holds exactly one
 * end marker followed directly by a date token that ends where it stands, nothing else date-like, no start word and no
 * recurrence word; otherwise undefined (and undefined when `written` isn't a real day).
 */
export function statedEnd(text: string, written: string): StatedEnd | undefined {
  if (typeof text !== "string" || !isConsolidationDay(written)) return undefined;
  const markers = [...text.matchAll(END_MARKER)];
  if (markers.length !== 1) return undefined;
  const marker = markers[0]!;
  if (START_WORDS.test(text)) return undefined;
  if (RECURRENCE.test(text)) return undefined;
  const at = (marker.index ?? 0) + marker[0].length;
  const after = text.slice(at);
  for (const [pattern, read] of DATE_TOKENS) {
    const m = pattern.exec(after);
    if (!m) continue;
    if (!TOKEN_ENDS.test(after.slice(m[0].length))) return undefined;
    // The one token counts once: everything else in the note must hold nothing date-like.
    const rest = `${text.slice(0, at)} ${after.slice(m[0].length)}`;
    if (DATE_LIKE.some((pattern) => pattern.test(rest))) return undefined;
    const day = read(m, written);
    return day ? { day, words: `${marker[0]}${m[0]}` } : undefined;
  }
  return undefined;
}

/** The note's end as a list: its one end, or none. */
export function statedEnds(text: string, written: string): StatedEnd[] {
  const end = statedEnd(text, written);
  return end ? [end] : [];
}
