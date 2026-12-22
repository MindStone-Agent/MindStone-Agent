// The cross-process file lock moved to a shared core module (#500 plan 3.5); this path keeps working.
export { withFileLock, FileLockTimeoutError, STALE_LOCK_MS, LOCK_WAIT_MS, LOCK_RETRY_MS } from "../config/file-lock.js";
