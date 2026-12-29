import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { FileLockTimeoutError, withFileLock, type FileLockClock } from "../config/file-lock.js";

/**
 * The answer a models.json writer gives when another process holds the lock past
 * the wait (LOCK_WAIT_MS). Admin routes answer it as a 409; a start-time pass skips
 * the provider.
 */
export const MODELS_JSON_BUSY = "models.json is busy; try again";

/** The answer a models.json writer gives when models.json is a link (#500, Q9). */
export const MODELS_JSON_LINK = "models.json is a link";

/** The lock file beside an agent directory's models.json. */
export function modelsFileLockPath(agentDir: string): string {
  return join(agentDir, "models.json.lock");
}

/**
 * Runs `body` while holding the one cross-process lock for `<agentDir>/models.json`
 * (#500 plan 3.5), so the gateway, the CLI setup and any other process never
 * interleave two read-merge-write cycles and lose one. Every core models.json
 * writer holds it across its read, merge and write.
 *
 * The agent directory is created at 0700 first: otherwise the lock's own folder
 * creation would make it with the usual mode, and a writer's later 0700 would do
 * nothing on a directory that already exists.
 *
 * `body` must be synchronous, short, and free of network work, and must not take
 * this lock again. A wait for the lock blocks the event loop (Atomics.wait) for at
 * most LOCK_WAIT_MS; a lock older than STALE_LOCK_MS is from a crashed writer and
 * is broken. Throws FileLockTimeoutError when the lock can't be had in time.
 * `clock` is for tests only (FileLockClock); production callers pass nothing.
 */
export function withModelsFileLock<T>(agentDir: string, body: () => T, clock?: FileLockClock): T {
  mkdirSync(agentDir, { recursive: true, mode: 0o700 });
  return withFileLock(modelsFileLockPath(agentDir), "models.json", body, clock);
}

/** Whether `error` is the models.json lock's timeout. */
export function isModelsFileBusy(error: unknown): error is FileLockTimeoutError {
  return error instanceof FileLockTimeoutError;
}
