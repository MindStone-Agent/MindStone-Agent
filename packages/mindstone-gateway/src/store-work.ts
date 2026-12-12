/**
 * Background work in a User agent's store, and removing that store (#391 part b).
 *
 * A turn's reply leaves work behind in its agent's store (the recall index, the working note, learning, the use check,
 * memory re-embedding), which runs after the run is over. Removing a User agent must not race it: the removal first
 * marks the agent removed in the index (every reader then treats it as gone), then waits for the work already running
 * in its store to finish, then removes its folder. Each piece of work checks the store when it starts: work for an agent
 * that is gone (removed, or marked removed) is dropped, never run, so nothing writes into the folder afterwards.
 * Default-store work is never held or dropped.
 */
import { agentStoreKey, isUserAgentStore, userAgentRecord, type MindStoneRuntimePaths } from "@mindstone-agent/core";

const inFlight = new Map<string, number>();

/** Whether this store may still be written to: the default store always; a User agent's while its record is there. */
export function storeLive(paths: MindStoneRuntimePaths | undefined): boolean {
  if (!paths || !isUserAgentStore(paths)) return true;
  const agent = paths as MindStoneRuntimePaths & { agentId: string };
  return userAgentRecord(paths.dataDir, agent.agentId) !== undefined;
}

/**
 * Run background work in a store: dropped (undefined) when the store is a User agent that is gone, otherwise run and
 * counted as running in that store until it settles, so a removal waits for it.
 */
export async function inLiveStore<T>(paths: MindStoneRuntimePaths | undefined, work: () => Promise<T>): Promise<T | undefined> {
  if (!storeLive(paths)) return undefined;
  const key = paths ? agentStoreKey(paths) : "default";
  inFlight.set(key, (inFlight.get(key) ?? 0) + 1);
  try {
    return await work();
  } finally {
    const left = (inFlight.get(key) ?? 1) - 1;
    if (left > 0) inFlight.set(key, left);
    else inFlight.delete(key);
  }
}

/** Waits until no background work runs in this store, at most `timeoutMs`; false when some still runs then. */
export async function drainStoreWork(storeKey: string, timeoutMs: number): Promise<boolean> {
  const until = Date.now() + timeoutMs;
  while ((inFlight.get(storeKey) ?? 0) > 0) {
    if (Date.now() >= until) return false;
    await new Promise<void>((resolve) => setTimeout(resolve, 50));
  }
  return true;
}
