/**
 * Which owner messages a settled rewind took back, for the working note (#317 phase 2, PR 2; #201).
 *
 * Exact: the conversation's path records each user message's gateway transcript entry id
 * (console-conversation-path.ts), so the rewind request names the taken-back entries (`userEntryIds`) and
 * those are retracted, no search.
 *
 * Legacy: a path written before ids were recorded has none. Then the request's hashes (`userHashes`, made
 * with conversationTextHash) are matched to transcript entries: for each, the newest earlier user entry with
 * that hash that the note hasn't already retracted. The transcript is append-only, so this can still pick a
 * dead copy the note never retracted; it is kept only for those paths, and the event says so.
 *
 * Regenerate: the taken-back entry at the new turn's position (the first taken back) with the same text as
 * the new message is moved to the new entry, and only when the new message passes the trust gate; otherwise
 * it is retracted. A moved entry's old id is added to `retracted` too (core's retractWorkingNoteSources).
 * On a legacy path, if the same text appears twice among the taken-back messages, `ids[0]` is the newest
 * copy (the hash matcher gives each hash the newest unclaimed entry), so that copy moves; exact paths move
 * the positional one.
 */
import type { TranscriptEntry } from "@mindstone-agent/core";
import { conversationTextHash } from "./console-conversation-path.js";

/**
 * Legacy: the transcript id each dropped hash stands for (undefined when none matches), in hash order,
 * never one in `retracted`, never the same entry twice.
 */
export function takenBackEntryIdsByHash(entries: readonly TranscriptEntry[], current: TranscriptEntry, hashes: readonly string[], retracted: readonly string[] = []): Array<string | undefined> {
  const at = entries.findIndex((entry) => entry.id === current.id);
  const dead = new Set(retracted);
  const earlier = entries.slice(0, at < 0 ? entries.length : at).filter((entry) => entry.role === "user" && typeof entry.text === "string" && !dead.has(entry.id));
  const taken = new Set<string>();
  return hashes.map((hash) => {
    for (let i = earlier.length - 1; i >= 0; i -= 1) {
      const entry = earlier[i]!;
      if (!taken.has(entry.id) && conversationTextHash(entry.text ?? "") === hash) {
        taken.add(entry.id);
        return entry.id;
      }
    }
    return undefined;
  });
}

/** Legacy: the matched ids only. */
export function takenBackEntryIds(entries: readonly TranscriptEntry[], current: TranscriptEntry, hashes: readonly string[], retracted: readonly string[] = []): string[] {
  return takenBackEntryIdsByHash(entries, current, hashes, retracted).filter((id): id is string => typeof id === "string");
}

export type WorkingNoteRewindChange = { retracted: string[]; moved?: { from: string[]; to: string }; legacyPath: boolean };

/**
 * The note's change for a settled rewind. `ownerWordsOnly`: the new message passes the trust gate (only
 * then can a regenerate move citations to it).
 */
export function workingNoteRewindChange(
  entries: readonly TranscriptEntry[],
  current: TranscriptEntry,
  request: unknown,
  options: { retracted?: readonly string[]; ownerWordsOnly: boolean },
): WorkingNoteRewindChange {
  const record = request as { userHashes?: unknown; userEntryIds?: unknown } | undefined;
  const hashes = Array.isArray(record?.userHashes) && record.userHashes.every((hash) => typeof hash === "string") ? (record.userHashes as string[]) : [];
  if (hashes.length === 0) return { retracted: [], legacyPath: false };
  const exactIds = Array.isArray(record?.userEntryIds) && record.userEntryIds.length === hashes.length && record.userEntryIds.every((id) => typeof id === "string" && id) ? (record.userEntryIds as string[]) : undefined;
  const ids: Array<string | undefined> = exactIds ?? takenBackEntryIdsByHash(entries, current, hashes, options.retracted ?? []);
  // A regenerate: the first taken-back message sits where the new one does; the same text, and a trusted new message.
  const first = ids[0];
  const regenerate = Boolean(first) && hashes[0] === conversationTextHash(current.text ?? "") && options.ownerWordsOnly;
  const retracted = ids.filter((id, index): id is string => typeof id === "string" && !(regenerate && index === 0));
  return { retracted, ...(regenerate ? { moved: { from: [first!], to: current.id } } : {}), legacyPath: !exactIds };
}
