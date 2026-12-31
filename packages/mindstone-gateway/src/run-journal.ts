/**
 * The gateway's run journal and the use check's in-flight markers (#199 part 1): how the trial's count script tells a
 * due turn left with no terminal event (NO-EVENT) by what ended its run. Ids and times only.
 *
 * `<dataDir>/gateway/runs.jsonl`, append-only and never trimmed:
 *   - at each boot, before the gateway accepts a turn: `{ "start": <ms>, "pid": <n>, "hostBootAt": <ms> | null,
 *     "inflightAtPriorEnd": [turnKey, ...] }`, written and flushed (fsync);
 *   - at a clean close, after closeForShutdown's skipped_shutdown events: `{ "close": <ms>, "pid": <n> }`.
 *   A start with no close before the next start is an unclean end.
 * `<dataDir>/gateway/use-check-inflight/<sha256 of turnKey>.json`: `{ "turnKey", "startedAt" }`, one per use-check
 * job, written when the job starts and removed when its terminal event is written (or the job ends). At boot, the
 * markers a run left are read into the start record's `inflightAtPriorEnd`, then cleared. A turnKey is
 * `<runId>/<reply entry id>`.
 * `hostBootAt`: the OS boot time the gateway runs on: Linux `btime` from /proc/stat; macOS `kern.boottime` from
 * `sysctl -n kern.boottime` (no shell, a 2-second limit); null when it can't be read.
 */
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { closeSync, fsyncSync, mkdirSync, openSync, readdirSync, readFileSync, rmSync, writeFileSync, writeSync } from "node:fs";
import { dirname, join } from "node:path";

export function runJournalPath(dataDir: string): string {
  return join(dataDir, "gateway", "runs.jsonl");
}

export function inflightMarkerDir(dataDir: string): string {
  return join(dataDir, "gateway", "use-check-inflight");
}

/** Append one record and flush it to disk. */
function appendRecord(path: string, record: Record<string, unknown>): void {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const fd = openSync(path, "a", 0o600);
  try {
    writeSync(fd, `${JSON.stringify(record)}\n`);
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
}

/** The host's OS boot time (ms), or null. */
export function hostBootAt(): number | null {
  try {
    if (process.platform === "linux") {
      const m = /^btime (\d+)$/m.exec(readFileSync("/proc/stat", "utf8"));
      return m ? Number(m[1]) * 1000 : null;
    }
    if (process.platform === "darwin") {
      const out = execFileSync("sysctl", ["-n", "kern.boottime"], { encoding: "utf8", timeout: 2000, stdio: ["ignore", "pipe", "ignore"] });
      const m = /sec\s*=\s*(\d+)/.exec(out);
      return m ? Number(m[1]) * 1000 : null;
    }
  } catch {
    // Not readable here: null.
  }
  return null;
}

const markerFile = (dataDir: string, turnKey: string) => join(inflightMarkerDir(dataDir), `${createHash("sha256").update(turnKey).digest("hex")}.json`);

/** The turnKeys of the markers a run left (each marker's own turnKey). */
function leftoverMarkers(dataDir: string): string[] {
  let names: string[];
  try {
    names = readdirSync(inflightMarkerDir(dataDir)).filter((name) => name.endsWith(".json")).sort();
  } catch {
    return [];
  }
  const keys: string[] = [];
  for (const name of names) {
    try {
      const parsed = JSON.parse(readFileSync(join(inflightMarkerDir(dataDir), name), "utf8")) as { turnKey?: unknown };
      keys.push(typeof parsed.turnKey === "string" ? parsed.turnKey : `unreadable:${name}`);
    } catch {
      keys.push(`unreadable:${name}`);
    }
  }
  return keys;
}

/**
 * At boot, before the gateway accepts a turn: the start record, with the markers the last run left (read before they
 * are cleared), written and flushed; then the markers are cleared.
 */
export function recordRunStart(dataDir: string, options: { now?: number; pid?: number; hostBootAt?: number | null } = {}): Record<string, unknown> {
  const inflightAtPriorEnd = leftoverMarkers(dataDir);
  const record = { start: options.now ?? Date.now(), pid: options.pid ?? process.pid, hostBootAt: options.hostBootAt === undefined ? hostBootAt() : options.hostBootAt, inflightAtPriorEnd };
  appendRecord(runJournalPath(dataDir), record);
  rmSync(inflightMarkerDir(dataDir), { recursive: true, force: true });
  return record;
}

/** At a clean close, after closeForShutdown's events. */
export function recordRunClose(dataDir: string, options: { now?: number; pid?: number } = {}): void {
  appendRecord(runJournalPath(dataDir), { close: options.now ?? Date.now(), pid: options.pid ?? process.pid });
}

/**
 * A clean close (index.ts, close()): the use check's live turns end first (closeForShutdown writes their
 * skipped_shutdown events), then the rest of the gateway stops, then the close record is written, at the end. A close
 * that throws before then writes none: the run reads as an unclean end.
 */
export async function endRun(queue: { closeForShutdown(): void }, dataDir: string, stopRest: () => Promise<void>, writeClose: (dataDir: string) => void = recordRunClose): Promise<void> {
  queue.closeForShutdown();
  await stopRest();
  try {
    writeClose(dataDir);
  } catch (error) {
    console.warn(`[mindstone] the run journal's close record could not be written: ${error instanceof Error ? error.message : String(error)}`);
  }
}

/** The markers, for the queue: written when a job starts, removed when its terminal event is written. Best effort. */
export function inflightMarkers(dataDir: () => string): { start(turnKey: string, startedAt: number): void; end(turnKey: string): void } {
  return {
    start(turnKey, startedAt) {
      try {
        mkdirSync(inflightMarkerDir(dataDir()), { recursive: true, mode: 0o700 });
        writeFileSync(markerFile(dataDir(), turnKey), `${JSON.stringify({ turnKey, startedAt })}\n`, { mode: 0o600 });
      } catch (error) {
        console.warn(`[mindstone] the use check's in-flight marker could not be written: ${error instanceof Error ? error.message : String(error)}`);
      }
    },
    end(turnKey) {
      try {
        rmSync(markerFile(dataDir(), turnKey), { force: true });
      } catch {
        // Gone already.
      }
    },
  };
}
