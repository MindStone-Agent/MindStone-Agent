import { closeSync, linkSync, mkdirSync, openSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { randomUUID } from "node:crypto";

/**
 * A lock older than this is from a crashed writer and is broken. The critical
 * section is a synchronous read and write of one small file, so 2 s is far
 * beyond any live holder; it must stay well under LOCK_WAIT_MS so a waiter
 * breaks an orphaned lock instead of giving up first (#63).
 */
const STALE_LOCK_MS = 2_000;
const LOCK_WAIT_MS = 5_000;

function sleepSync(ms: number): void {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

/**
 * Run `body` while holding an exclusive lock file, so a read-change-write of
 * one small file by this process is never interleaved with another process's
 * (#63, #76). Synchronous, so nothing in this process interleaves with it
 * either. `body` must be short and must not take the same lock again. Throws
 * `<what> is locked` when the lock can't be had in time.
 */
export function withFileLock<T>(lockPath: string, what: string, body: () => T): T {
  mkdirSync(dirname(lockPath), { recursive: true });
  const deadline = Date.now() + LOCK_WAIT_MS;
  let fd: number | undefined;
  const token = `${process.pid}:${randomUUID()}`;
  while (fd === undefined) {
    try {
      fd = openSync(lockPath, "wx");
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
      try {
        // Break a stale lock by renaming it to a name only this waiter
        // uses, then checking it is the lock that was judged stale. A rename
        // is atomic, so two waiters can't both break it. If the renamed file
        // turns out not to be the stale one (another waiter broke and
        // retook the lock in between), it is linked back, unless a third
        // process took the free path in that instant (#63 review).
        const holder = readFileSync(lockPath, "utf-8");
        if (Date.now() - statSync(lockPath).mtimeMs > STALE_LOCK_MS) {
          const claimed = `${lockPath}.stale-${randomUUID().slice(0, 8)}`;
          renameSync(lockPath, claimed);
          if (readFileSync(claimed, "utf-8") === holder && Date.now() - statSync(claimed).mtimeMs > STALE_LOCK_MS) {
            unlinkSync(claimed);
          } else {
            try {
              linkSync(claimed, lockPath);
            } catch {
              // A new holder took the path meanwhile; theirs stands.
            }
            unlinkSync(claimed);
          }
        }
      } catch {
        // The holder released it meanwhile, or another waiter broke it; retry.
      }
      if (Date.now() > deadline) throw new Error(`${what} is locked`);
      sleepSync(5);
      continue;
    }
    try {
      writeFileSync(fd, token);
    } catch (error) {
      // Don't leave a lock with no owner behind (ENOSPC, EIO).
      closeSync(fd);
      try {
        unlinkSync(lockPath);
      } catch {
        // Already gone.
      }
      throw error;
    }
  }
  try {
    return body();
  } finally {
    closeSync(fd);
    // Release only our own lock: if this process was suspended past the
    // stale threshold, another process may have broken it and taken a new
    // one, which must stand (#63 review).
    try {
      if (readFileSync(lockPath, "utf-8") === token) unlinkSync(lockPath);
    } catch {
      // Already gone.
    }
  }
}
