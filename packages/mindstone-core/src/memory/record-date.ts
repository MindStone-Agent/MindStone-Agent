/**
 * The one dating rule for memory records (#120): what the memory search tool shows as a record's
 * date, and what every listing sorts and cuts by and every date filter tests, so they can't drift.
 * A record's date is its stored date (a transcript entry's time, the sqlite source timestamp); else,
 * for a journal, the date in its file name (the start of that day in the given zone); else its
 * file's last change. A record with none of these has no date.
 */
import { statSync } from "node:fs";
import { basename } from "node:path";

export type MemoryRecordDateSource = "stored" | "journal file name" | "file modified";
export type MemoryRecordDate = { at: number; source: MemoryRecordDateSource };
/** What dating needs of a record: a hit, a document, or an index row shaped like one. */
export type MemoryDatable = { kind: string; path?: string | null; timestamp?: string; metadata?: Record<string, unknown> };

const formatters = new Map<string, Intl.DateTimeFormat>();
function zoneFormatter(timeZone: string): Intl.DateTimeFormat {
  let formatter = formatters.get(timeZone);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat("en-US", {
      timeZone,
      hourCycle: "h23",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      weekday: "short",
    });
    formatters.set(timeZone, formatter);
  }
  return formatter;
}

export type ZoneParts = { year: number; month: number; day: number; hour: number; minute: number; second: number; isoWeekday: number };
const WEEKDAYS: Record<string, number> = { Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6, Sun: 7 };

export function zoneParts(ms: number, timeZone: string): ZoneParts {
  const parts = Object.fromEntries(zoneFormatter(timeZone).formatToParts(new Date(ms)).map((part) => [part.type, part.value]));
  return {
    year: Number(parts.year),
    month: Number(parts.month),
    day: Number(parts.day),
    hour: Number(parts.hour) % 24,
    minute: Number(parts.minute),
    second: Number(parts.second),
    isoWeekday: WEEKDAYS[parts.weekday] ?? 1,
  };
}

/** The zone's offset from UTC at an instant, in ms. */
function zoneOffset(ms: number, timeZone: string): number {
  const p = zoneParts(ms, timeZone);
  return Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - Math.floor(ms / 1000) * 1000;
}

/** Midnight that starts a calendar day in the zone, as a UTC instant. Day and month may overflow (Date.UTC carries them). */
export function zoneDayStart(year: number, month: number, day: number, timeZone: string): number {
  const guess = Date.UTC(year, month - 1, day);
  const offset = zoneOffset(guess, timeZone);
  const first = guess - offset;
  const corrected = zoneOffset(first, timeZone);
  return corrected === offset ? first : guess - corrected;
}

export function memoryRecordDate(record: MemoryDatable, timeZone: string): MemoryRecordDate | undefined {
  const stored = typeof record.metadata?.sourceTimestamp === "string" ? record.metadata.sourceTimestamp : record.timestamp;
  const storedAt = stored ? Date.parse(stored) : Number.NaN;
  if (Number.isFinite(storedAt)) return { at: storedAt, source: "stored" };
  if (record.kind === "journal" && record.path) {
    const named = /(\d{4})-(\d{2})-(\d{2})/.exec(basename(record.path));
    const [year, month, day] = named ? [Number(named[1]), Number(named[2]), Number(named[3])] : [0, 0, 0];
    // Only a real calendar date (2026-02-30 doesn't roll over to March); otherwise the file's change.
    const check = new Date(Date.UTC(year, month - 1, day));
    if (named && check.getUTCFullYear() === year && check.getUTCMonth() === month - 1 && check.getUTCDate() === day) {
      return { at: zoneDayStart(year, month, day, timeZone), source: "journal file name" };
    }
  }
  if (record.path) {
    try {
      return { at: statSync(record.path).mtimeMs, source: "file modified" };
    } catch {
      // Gone since it was indexed: no date.
    }
  }
  return undefined;
}

/** The record's date in ms, 0 when it has none (it sorts last in a newest-first listing). */
export function memoryRecordDateMs(record: MemoryDatable, timeZone: string): number {
  return memoryRecordDate(record, timeZone)?.at ?? 0;
}

/** Whether the record's date is in [since, until). A record with no date is in no range. */
export function memoryRecordInRange(record: MemoryDatable, range: { since?: string; until?: string; timeZone: string }): boolean {
  if (!range.since && !range.until) return true;
  const date = memoryRecordDate(record, range.timeZone);
  if (!date) return false;
  if (range.since && date.at < Date.parse(range.since)) return false;
  if (range.until && date.at >= Date.parse(range.until)) return false;
  return true;
}
