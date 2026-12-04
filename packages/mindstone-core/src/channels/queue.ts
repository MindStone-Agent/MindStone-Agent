import { closeSync, fsyncSync, mkdirSync, openSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomUUID } from "node:crypto";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import type { ConnectorOutboundMessage } from "./connector.js";
import { withFileLock } from "./file-lock.js";

/**
 * Persistent outbound delivery queue (issue #16). One JSON file per connector
 * under <dataDir>/connectors/<id>/queue.json. Deliveries retry up to
 * maxAttempts, then dead-letter — entries are never silently dropped, and the
 * queue survives Gateway restarts.
 */
export type ConnectorQueueEntryStatus = "pending" | "delivered" | "dead";

export type ConnectorQueueEntry = {
  id: string;
  connectorId: string;
  message: ConnectorOutboundMessage;
  status: ConnectorQueueEntryStatus;
  attempts: number;
  maxAttempts: number;
  enqueuedAt?: string;
  lastError?: string;
  deliveredAt?: string;
  /** Epoch ms before which a failed entry isn't retried (exponential backoff). */
  nextAttemptAt?: number;
  /** The approved action this entry sends, so an interrupted approve can be completed (#77 review). */
  approvalId?: string;
};

type QueueFile = {
  entries: ConnectorQueueEntry[];
};

export type ConnectorQueueStatus = {
  connectorId: string;
  pending: number;
  delivered: number;
  dead: number;
  /** Set when the queue file can't be read; the counts are then unknown, not 0 (#77 review). */
  error?: string;
};

// With backoff doubling from RETRY_BASE_MS, eight attempts span about four
// minutes, so a short outage no longer dead-letters replies in milliseconds
// (#77 review).
const DEFAULT_MAX_ATTEMPTS = 8;
const RETRY_BASE_MS = 2_000;
const RETRY_MAX_MS = 5 * 60_000;
/**
 * A send that hasn't settled after this counts as failed, so one hung send
 * can't stall the drain (#77 review). It is not sent again by this process while it may
 * still be running, and a late success counts as delivered (#77 round 3).
 */
const SEND_TIMEOUT_MS = 60_000;
/**
 * A send that still hasn't settled after this is given up on (#91): the entry
 * is dead-lettered, with an error that says it may or may not have gone out,
 * and nothing is held for it any more. Dead, not retried: a second send could
 * double a message the first one delivered.
 */
const SEND_HARD_CAP_MS = 15 * 60_000;
/** Waits between tries to record a send that succeeded after its timeout (#91): about a minute and a half in all. */
const LATE_RECORD_RETRY_MS = [1_000, 2_000, 5_000, 15_000, 30_000, 30_000];
/**
 * Delivered entries kept for status and history; older ones are pruned. An
 * entry that sends an approved action is never pruned: it is the record that
 * the approval was queued (#77 review).
 */
const DELIVERED_KEEP = 500;

/**
 * Sends that timed out but haven't settled, by queue file and entry id. Such
 * an entry isn't retried until its send settles, so a slow send is never
 * repeated in this process (#77 round 3); if it succeeds late, the entry is
 * recorded as delivered. The marker goes when the send's outcome is on disk:
 * a late success that can't be recorded keeps it, so this process never sends
 * that entry again (#91).
 */
const sendsInFlight = new Map<string, Promise<void>>();

/** One drain per queue file in this process; a drain requested mid-drain runs once more after it (#63). */
const drainsInFlight = new Map<string, { promise: Promise<ConnectorQueueStatus>; again: boolean }>();

export function connectorDataDir(connectorId: string, paths?: MindStoneRuntimePaths): string {
  const resolved = paths ?? runtimePathsFromEnv();
  return join(resolved.dataDir, "connectors", connectorId);
}

export type ConnectorDrainOptions = {
  now?: string;
  nowMs?: number;
  /** After this a send counts as failed and the drain moves on; the send itself may still finish. */
  sendTimeoutMs?: number;
  /** After this a send that still hasn't finished is dead-lettered (#91). */
  sendHardCapMs?: number;
  /** Waits between tries to record a late success (#91). */
  lateRecordRetryMs?: number[];
  /** Told what a drain had to give up on; the default writes it to the log. */
  onNotice?: (message: string) => void;
};

export class ConnectorDeliveryQueue {
  readonly connectorId: string;
  readonly #path: string;

  constructor(connectorId: string, options: { paths?: MindStoneRuntimePaths; path?: string } = {}) {
    this.connectorId = connectorId;
    this.#path = options.path ?? join(connectorDataDir(connectorId, options.paths), "queue.json");
  }

  get path(): string {
    return this.#path;
  }

  /**
   * The queue file. A missing file is an empty queue. Any other read error
   * throws, so a write never replaces a queue it couldn't read (#77 review:
   * EACCES or a truncated file used to read as empty and the next write
   * wiped every entry). A file that reads but doesn't parse throws too;
   * under the lock (moveAside) it is first moved aside as
   * queue.json.corrupt-<time> for recovery, so the next write starts a new
   * queue. Reads outside the lock never rename anything (#77 review).
   */
  #read(moveAside = false): QueueFile {
    let raw: string;
    try {
      raw = readFileSync(this.#path, "utf-8");
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return { entries: [] };
      throw error;
    }
    try {
      const parsed = JSON.parse(raw);
      if (parsed && typeof parsed === "object" && Array.isArray((parsed as QueueFile).entries)) return parsed as QueueFile;
    } catch {
      // Handled below.
    }
    if (!moveAside) throw new Error(`connector queue ${this.#path} is unreadable (not valid queue JSON)`);
    const aside = `${this.#path}.corrupt-${Date.now()}`;
    try {
      renameSync(this.#path, aside);
    } catch {
      // Leave it; the throw below still stops the write.
    }
    throw new Error(`connector queue ${this.#path} was unreadable and was moved aside to ${aside}`);
  }

  #write(file: QueueFile): void {
    mkdirSync(dirname(this.#path), { recursive: true });
    const temp = `${this.#path}.tmp-${randomUUID().slice(0, 8)}`;
    try {
      const fd = openSync(temp, "w");
      try {
        writeFileSync(fd, `${JSON.stringify(file, null, 2)}\n`);
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
      renameSync(temp, this.#path);
    } catch (error) {
      // Don't leave a copy of the queue (message bodies) behind.
      try {
        unlinkSync(temp);
      } catch {
        // Never created.
      }
      throw error;
    }
    // Make the rename itself durable.
    try {
      const dirFd = openSync(dirname(this.#path), "r");
      try {
        fsyncSync(dirFd);
      } finally {
        closeSync(dirFd);
      }
    } catch {
      // Some filesystems don't allow fsync on a directory.
    }
  }

  /**
   * Read, change and write the queue file under an exclusive lock file, so a
   * write from another process (the CLI enqueues approved sends) is never
   * overwritten by a stale copy (#63). Synchronous, so nothing in this
   * process interleaves with it either.
   */
  #mutate<T>(change: (file: QueueFile) => T): T {
    mkdirSync(dirname(this.#path), { recursive: true });
    return withFileLock(`${this.#path}.lock`, `connector queue ${this.#path}`, () => {
      const file = this.#read(true);
      const result = change(file);
      this.#write(file);
      return result;
    });
  }

  #newEntry(message: ConnectorOutboundMessage, options: { maxAttempts?: number; now?: string }): ConnectorQueueEntry {
    return {
      id: randomUUID(),
      connectorId: this.connectorId,
      message,
      status: "pending",
      attempts: 0,
      maxAttempts: options.maxAttempts ?? DEFAULT_MAX_ATTEMPTS,
      enqueuedAt: options.now,
    };
  }

  enqueue(message: ConnectorOutboundMessage, options: { maxAttempts?: number; now?: string } = {}): ConnectorQueueEntry {
    const entry = this.#newEntry(message, options);
    this.#mutate((file) => {
      file.entries.push(entry);
    });
    return entry;
  }

  /**
   * Queue the send for an approved action, at most once: the check for an
   * existing entry with this approval id and the write happen under the same
   * lock, so two approves at once queue it once (#77 review). `queued` is
   * false when an entry already existed (pending, delivered or dead).
   */
  enqueueForApproval(
    message: ConnectorOutboundMessage,
    approvalId: string,
    options: { maxAttempts?: number; now?: string; stillApproved?: () => boolean } = {},
  ): { entry?: ConnectorQueueEntry; queued: boolean; refused?: boolean } {
    return this.#mutate((file) => {
      const existing = file.entries.find((entry) => entry.approvalId === approvalId);
      if (existing) return { entry: { ...existing }, queued: false };
      // Checked under the lock, just before writing: an approval undone or
      // rejected meanwhile is never queued (#77 round 3).
      if (options.stillApproved && !options.stillApproved()) return { queued: false, refused: true };
      const entry = { ...this.#newEntry(message, options), approvalId };
      file.entries.push(entry);
      return { entry: { ...entry }, queued: true };
    });
  }

  /**
   * Run `decide` under the queue's lock with whether an entry for this
   * approval exists, so an approval is undone only while nothing can queue it
   * (#77 round 3). Nothing in the queue changes.
   */
  withApprovalLocked<T>(approvalId: string, decide: (queued: boolean) => T): T {
    return this.#mutate((file) => decide(file.entries.some((entry) => entry.approvalId === approvalId)));
  }

  /** Whether an entry (any status) sends this approved action. A read outside the lock, for refusals only. */
  hasApprovalEntry(approvalId: string): boolean {
    return this.#read().entries.some((entry) => entry.approvalId === approvalId);
  }

  /** Pending entries. Throws if the queue file can't be read, rather than reading it as empty. */
  pending(): ConnectorQueueEntry[] {
    return this.#read().entries.filter((entry) => entry.status === "pending");
  }

  /**
   * Attempt delivery of every pending entry through `deliver`. A throwing
   * delivery increments attempts; entries exceeding maxAttempts dead-letter
   * with the last error preserved.
   *
   * Only one drain per queue runs at a time in this process; a drain asked
   * for while one is running makes it do one more pass, so an entry enqueued
   * mid-drain still goes out promptly and nothing is sent twice (#63). Each
   * entry is claimed (attempts counted) before its send and settled after it
   * with a fresh read, so a concurrent enqueue is never lost.
   */
  async drain(
    deliver: (entry: ConnectorQueueEntry) => Promise<void>,
    options: ConnectorDrainOptions = {},
  ): Promise<ConnectorQueueStatus> {
    const running = drainsInFlight.get(this.#path);
    if (running) {
      running.again = true;
      return running.promise;
    }
    const state = { promise: undefined as unknown as Promise<ConnectorQueueStatus>, again: false };
    state.promise = (async () => {
      try {
        do {
          state.again = false;
          await this.#drainOnce(deliver, options);
        } while (state.again);
        return this.status();
      } finally {
        drainsInFlight.delete(this.#path);
      }
    })();
    drainsInFlight.set(this.#path, state);
    return state.promise;
  }

  /**
   * Records a send that succeeded after its timeout. The queue file can be
   * busy or unwritable just then, so it is tried again for a while; if it
   * still can't be written this throws, and the caller keeps the entry marked
   * as in flight so that it is not sent a second time by this process.
   */
  async #recordLateSuccess(id: string, options: ConnectorDrainOptions): Promise<void> {
    const waits = options.lateRecordRetryMs ?? LATE_RECORD_RETRY_MS;
    for (let attempt = 0; ; attempt += 1) {
      try {
        this.#mutate((file) => {
          const entry = file.entries.find((candidate) => candidate.id === id);
          if (entry && entry.status !== "delivered") {
            entry.status = "delivered";
            entry.deliveredAt = options.now;
            entry.lastError = undefined;
            entry.nextAttemptAt = undefined;
          }
        });
        return;
      } catch (error) {
        if (attempt >= waits.length) throw error;
        await new Promise<void>((resolve) => setTimeout(resolve, waits[attempt]).unref?.());
      }
    }
  }

  async #drainOnce(
    deliver: (entry: ConnectorQueueEntry) => Promise<void>,
    options: ConnectorDrainOptions,
  ): Promise<void> {
    const timeoutMs = options.sendTimeoutMs ?? SEND_TIMEOUT_MS;
    const hardCapMs = options.sendHardCapMs ?? SEND_HARD_CAP_MS;
    const say = options.onNotice ?? ((message: string) => console.warn(`[mindstone] [queue] ${this.connectorId}: ${message}`));
    // A notice that throws must not fail a drain or leave a rejection unhandled.
    const notice = (message: string): void => {
      try {
        say(message);
      } catch {
        // Nothing to do: the queue file holds the outcome.
      }
    };
    // The clock for backoff; tests pass nowMs to step past it.
    const clock = () => options.nowMs ?? Date.now();
    for (const { id } of this.pending()) {
      // A send of this entry that timed out is still running: don't send it again.
      if (sendsInFlight.has(`${this.#path}\0${id}`)) continue;
      const claimed = this.#mutate((file) => {
        const entry = file.entries.find((candidate) => candidate.id === id);
        if (!entry || entry.status !== "pending") return undefined;
        // Still backing off after a failure: a later drain retries it.
        if (entry.nextAttemptAt !== undefined && entry.nextAttemptAt > clock()) return undefined;
        entry.attempts += 1;
        return { ...entry };
      });
      if (!claimed) continue;
      let error: unknown;
      let timer: ReturnType<typeof setTimeout> | undefined;
      let timedOut = false;
      const sending = deliver(claimed);
      try {
        await Promise.race([
          sending,
          new Promise<never>((_, reject) => {
            timer = setTimeout(() => {
              timedOut = true;
              reject(new Error(`send timed out after ${timeoutMs} ms`));
            }, timeoutMs);
          }),
        ]);
      } catch (caught) {
        error = caught ?? new Error("delivery failed");
      } finally {
        clearTimeout(timer);
      }
      if (timedOut) {
        const key = `${this.#path}\0${id}`;
        const settle = (async (): Promise<void> => {
          let cap: ReturnType<typeof setTimeout> | undefined;
          const outcome = await Promise.race([
            sending.then(() => "sent" as const, () => "failed" as const),
            new Promise<"never">((resolve) => {
              cap = setTimeout(() => resolve("never"), hardCapMs);
              cap.unref?.();
            }),
          ]);
          clearTimeout(cap);
          // A late failure: the timeout already counted it, and the entry is retried after its backoff.
          if (outcome === "failed") return;
          if (outcome === "sent") {
            await this.#recordLateSuccess(id, options);
            return;
          }
          // Never settled (#91): given up on, said, and no longer held. Should it succeed after all,
          // that is still recorded: listened for first, so that a write that fails below can't lose it.
          void sending.then(() => this.#recordLateSuccess(id, options)).catch(() => undefined);
          const waits = options.lateRecordRetryMs ?? LATE_RECORD_RETRY_MS;
          let gaveUp = false;
          for (let attempt = 0; ; attempt += 1) {
            try {
              gaveUp = this.#mutate((file) => {
                const entry = file.entries.find((candidate) => candidate.id === id);
                // Only an entry still waiting: one that ran out of attempts keeps its own error, and
                // one delivered meanwhile stays delivered.
                if (!entry || entry.status !== "pending") return false;
                entry.status = "dead";
                entry.lastError = `send did not finish within ${Math.round(hardCapMs / 1000)} s of timing out and was given up on; it may or may not have been delivered`;
                entry.nextAttemptAt = undefined;
                return true;
              });
              break;
            } catch (error) {
              if (attempt >= waits.length) throw error;
              await new Promise<void>((resolve) => setTimeout(resolve, waits[attempt]).unref?.());
            }
          }
          if (gaveUp) notice(`a send (entry ${id}) did not finish within ${Math.round(hardCapMs / 1000)} s of timing out and was dead-lettered; it may or may not have been delivered`);
        })();
        sendsInFlight.set(key, settle);
        void settle.then(
          () => sendsInFlight.delete(key),
          (failure) => {
            // The outcome is not on disk. The marker stays, so this process does not send the entry
            // again; a restart will, since the file still says pending. (After a hard cap whose
            // write failed, a send that succeeds later is still recorded by its own listener; the
            // marker then stays for an entry that is delivered, which is never drained again.)
            notice(`what became of the send of entry ${id} could not be recorded (${failure instanceof Error ? failure.message : String(failure)}); it will not be sent again until the gateway restarts`);
          },
        );
      }
      this.#mutate((file) => {
        const entry = file.entries.find((candidate) => candidate.id === id);
        if (!entry) return;
        if (error === undefined) {
          entry.status = "delivered";
          entry.deliveredAt = options.now;
          entry.lastError = undefined;
          entry.nextAttemptAt = undefined;
        } else {
          entry.lastError = error instanceof Error ? error.message : String(error);
          if (entry.attempts >= entry.maxAttempts) {
            entry.status = "dead";
          } else {
            entry.nextAttemptAt = clock() + Math.min(RETRY_BASE_MS * 2 ** (entry.attempts - 1), RETRY_MAX_MS);
          }
        }
        // Keep the file bounded: drop the oldest delivered entries. An
        // approval's entry stays as the record that it was queued, but past
        // the newest DELIVERED_KEEP its message body is dropped (#77 round 3).
        const delivered = file.entries.filter((candidate) => candidate.status === "delivered" && !candidate.approvalId);
        if (delivered.length > DELIVERED_KEEP) {
          const drop = new Set(delivered.slice(0, delivered.length - DELIVERED_KEEP).map((candidate) => candidate.id));
          file.entries = file.entries.filter((candidate) => !drop.has(candidate.id));
        }
        const deliveredApprovals = file.entries.filter((candidate) => candidate.status === "delivered" && candidate.approvalId);
        for (const old of deliveredApprovals.slice(0, Math.max(0, deliveredApprovals.length - DELIVERED_KEEP))) {
          old.message = { text: "" };
        }
      });
    }
  }

  status(): ConnectorQueueStatus {
    let file: QueueFile;
    try {
      file = this.#read();
    } catch (error) {
      return {
        connectorId: this.connectorId,
        pending: 0,
        delivered: 0,
        dead: 0,
        error: error instanceof Error ? error.message : String(error),
      };
    }
    return {
      connectorId: this.connectorId,
      pending: file.entries.filter((entry) => entry.status === "pending").length,
      delivered: file.entries.filter((entry) => entry.status === "delivered").length,
      dead: file.entries.filter((entry) => entry.status === "dead").length,
    };
  }

  deadLetters(): ConnectorQueueEntry[] {
    return this.#read().entries.filter((entry) => entry.status === "dead");
  }
}
