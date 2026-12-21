import type { AdminAgentsWriteDeps } from "./agents-write.js";

/** Admin writes run one at a time, so each reads the config and permission it writes against. */
let adminWriteChain: Promise<void> = Promise.resolve();
export function withAdminWriteLock<T>(work: () => T | Promise<T>): Promise<T> {
  const run = adminWriteChain.then(work);
  adminWriteChain = run.then(() => undefined, () => undefined);
  return run;
}

/**
 * The Agents page's write routes' deps (#674) with the admin write lock bound in. The gateway (index.ts) builds the
 * write routes' deps only through this, and the write smoke builds its in-process deps the same way, so the lock the
 * smoke holds is the one the routes run under.
 */
export function adminAgentsWriteDepsWithLock(deps: Omit<AdminAgentsWriteDeps, "writeLock">): AdminAgentsWriteDeps {
  return { ...deps, writeLock: withAdminWriteLock };
}
