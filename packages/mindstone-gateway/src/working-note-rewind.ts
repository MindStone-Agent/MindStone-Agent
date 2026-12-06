/**
 * Which owner messages a settled rewind took back, for the working note (#317 phase 2, PR 2; #201).
 *
 * The rewind request names the taken-back user messages by hash (`userHashes`, made with
 * conversationTextHash, as the conversation's path is). The transcript is append-only, so a hash can match
 * an entry an earlier rewind already took back (the same text sent on two branches): those, listed in the
 * note's `retracted`, are skipped, and the newest remaining earlier user entry with that hash is the one.
 */
import type { TranscriptEntry } from "@mindstone-agent/core";
import { conversationTextHash } from "./console-conversation-path.js";

/** The transcript ids the dropped hashes stand for, oldest hash first, never one in `retracted`. */
export function takenBackEntryIds(entries: readonly TranscriptEntry[], current: TranscriptEntry, hashes: readonly string[], retracted: readonly string[] = []): string[] {
  if (hashes.length === 0) return [];
  const at = entries.findIndex((entry) => entry.id === current.id);
  const dead = new Set(retracted);
  const earlier = entries.slice(0, at < 0 ? entries.length : at).filter((entry) => entry.role === "user" && typeof entry.text === "string" && !dead.has(entry.id));
  const taken: string[] = [];
  for (const hash of hashes) {
    for (let i = earlier.length - 1; i >= 0; i -= 1) {
      const entry = earlier[i]!;
      if (!taken.includes(entry.id) && conversationTextHash(entry.text ?? "") === hash) {
        taken.push(entry.id);
        break;
      }
    }
  }
  return taken;
}

/**
 * The note's change for a settled rewind: taken-back messages are retracted, except one with the same text
 * as this turn's message (a regenerate), whose citations and queue place move to this turn's entry.
 */
export function workingNoteRewindChange(entries: readonly TranscriptEntry[], current: TranscriptEntry, request: unknown, retracted: readonly string[] = []): { retracted: string[]; moved?: { from: string[]; to: string } } {
  const hashes = (request as { userHashes?: unknown } | undefined)?.userHashes;
  if (!Array.isArray(hashes) || !hashes.every((hash) => typeof hash === "string")) return { retracted: [] };
  const ids = takenBackEntryIds(entries, current, hashes as string[], retracted);
  const currentHash = conversationTextHash(current.text ?? "");
  const byId = new Map(entries.map((entry) => [entry.id, entry]));
  const from = ids.filter((id) => conversationTextHash(byId.get(id)?.text ?? "") === currentHash);
  return { retracted: ids.filter((id) => !from.includes(id)), ...(from.length ? { moved: { from, to: current.id } } : {}) };
}
