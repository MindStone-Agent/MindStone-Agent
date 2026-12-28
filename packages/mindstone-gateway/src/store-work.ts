/**
 * Work in a User agent's store, and removing that store (#391 part b).
 *
 * A removal must not race what writes into the store: a turn (from its owner check to its end) and the background work
 * a reply leaves (the recall index, the working note, learning, the use check, memory re-embedding). The removal first
 * marks the agent removed in the index (every reader then treats it as gone, so a turn or job that starts after the
 * mark is refused or dropped), then waits for the turns and jobs already holding the store, then removes its folder.
 * Turns hold the store through holdStoreFor (released when their request ends); background jobs through inLiveStore.
 * Default-store work is never held or dropped.
 *
 * The owner's approve route (user-api.ts) writes into a User agent's store without a hold. The memory file and the
 * decision note are written under the admin write lock, and the index right after it, synchronously, in the same step; a
 * removal withdraws every pending proposal under that lock before its folder goes, so an approve either finishes all
 * three writes first or finds the proposal withdrawn.
 * Not covered: a new writer into an agent store that takes neither and isn't ordered that way (a new one must do one of
 * the three), and work that holds the store longer than the removal waits (the removal then answers 202, and the owner's
 * retry or the next start finishes it).
 */
import { existsSync, writeFileSync } from "node:fs";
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

/**
 * Hold a store for a request's turn, from right after its owner check to the end of the request (releaseHolds): a
 * removal waits for it. False, and nothing held, when the store is a User agent that is gone (the turn gets the 404).
 */
const requestHolds = new WeakMap<object, string[]>();
export function holdStoreFor(request: object, paths: MindStoneRuntimePaths): boolean {
  if (!storeLive(paths)) return false;
  const key = agentStoreKey(paths);
  inFlight.set(key, (inFlight.get(key) ?? 0) + 1);
  requestHolds.set(request, [...(requestHolds.get(request) ?? []), key]);
  return true;
}

/** Let go of every store this request holds (when it ends, whatever happened). */
export function releaseHolds(request: object): void {
  for (const key of requestHolds.get(request) ?? []) {
    const left = (inFlight.get(key) ?? 1) - 1;
    if (left > 0) inFlight.set(key, left);
    else inFlight.delete(key);
  }
  requestHolds.delete(request);
}

/**
 * Tests only: with MINDSTONE_TEST_TURN_PAUSE_FILE set in the gateway's environment, a User agent's turn that holds its
 * store waits here while that file exists (at most 20 seconds), after writing `<file>.reached`, so a smoke can send a
 * removal while a turn is past its owner check. The doctor fails while the variable is set.
 */
export const TEST_TURN_PAUSE_ENV = "MINDSTONE_TEST_TURN_PAUSE_FILE";
export async function testTurnPause(): Promise<void> {
  const file = process.env[TEST_TURN_PAUSE_ENV];
  if (!file || !existsSync(file)) return;
  writeFileSync(`${file}.reached`, "");
  const until = Date.now() + 20_000;
  while (existsSync(file) && Date.now() < until) await new Promise<void>((resolve) => setTimeout(resolve, 50));
}
