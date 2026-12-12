import { createHash } from "node:crypto";
/**
 * Pi session ids: repaired on load, and never handed out twice (#521).
 *
 * Pi walks a session from its leaf to the root by `parentId` (`buildSessionPath`, behind `getBranch()` and the
 * session context) with no visited set. Pi's `generateId` makes an 8-hex-character id and checks it only against the
 * in-memory `byId`. The resume cap (pi-session-resume-cap.ts) shrinks `byId` to the entries it keeps, so an id that is
 * still in the file can be handed out again. On the next full load the later entry wins the id, an older entry's child
 * now points at the newer one, and the walk loops until `RangeError: Invalid array length`. That conversation can then
 * never be loaded again.
 *
 * Two halves:
 * - `repairPiSessionTreeInMemory`, right after every `SessionManager.open`: each reference (`parentId`, a compaction's
 *   `firstKeptEntryId`, a label's `targetId`, a branch summary's `fromId`) resolves to the most recent entry with that
 *   id EARLIER in the file, since Pi only writes a reference to an entry that already exists. Earlier duplicates get a
 *   unique id in memory (`<id>~dup<n>`), the same on every load. A last pass cuts to the root any parent that isn't an
 *   entry earlier in the file (a later entry, or an id that only a renamed duplicate now has), so parents come before
 *   children for any file, Pi's or crafted, and no walk can loop. The file on disk is never rewritten. (The design
 *   follows the predecessor project's fix for the same defect.)
 * - `reservePiSessionIds`, when the resume cap drops entries: their ids stay taken for id generation, so no new entry
 *   can reuse one.
 */

type PiTreeEntry = {
  type: string;
  id: string;
  parentId?: string | null;
  label?: string;
  targetId?: string;
  [key: string]: unknown;
};

type PiFileEntry = PiTreeEntry | { type: "session"; id?: string };

type PiSessionInternals = {
  fileEntries?: PiFileEntry[];
  byId?: Map<string, PiTreeEntry>;
  labelsById?: Map<string, string>;
  labelTimestampsById?: Map<string, string>;
  leafId?: string | null;
  getSessionFile?: () => string | undefined;
};

export type PiSessionTreeRepairStats = {
  action: "noop" | "repaired" | "unsupported";
  /** Entries whose id an earlier entry already had (each is one collision). */
  duplicateIds: number;
  /** Entries whose parentId isn't an earlier entry, whether it names a later entry or none in the file (cut to the root). */
  forwardParents: number;
};

/** Id references other than `parentId`, by entry type. */
const REFERENCE_FIELDS: Record<string, string> = {
  compaction: "firstKeptEntryId",
  label: "targetId",
  branch_summary: "fromId",
};

const warnedFiles = new Set<string>();

function isTreeEntry(entry: PiFileEntry | undefined): entry is PiTreeEntry {
  return Boolean(entry) && entry!.type !== "session" && typeof (entry as { id?: unknown }).id === "string";
}

/**
 * Repairs duplicate ids and forward parent references in an opened session manager's in-memory tree. O(n); when the
 * tree is sound it only reads. Call it right after `SessionManager.open`, before anything walks the branch.
 */
export function repairPiSessionTreeInMemory(sessionManager: unknown): PiSessionTreeRepairStats {
  const sm = sessionManager as PiSessionInternals;
  if (!Array.isArray(sm.fileEntries) || !(sm.byId instanceof Map)) return { action: "unsupported", duplicateIds: 0, forwardParents: 0 };
  const entries = sm.fileEntries;

  // Detect. `lastIndex`: each id's final occurrence.
  const lastIndex = new Map<string, number>();
  entries.forEach((entry, index) => {
    if (isTreeEntry(entry)) lastIndex.set(entry.id, index);
  });
  const seen = new Set<string>();
  let duplicateIds = 0;
  let forwardParents = 0;
  for (const entry of entries) {
    if (!isTreeEntry(entry)) continue;
    const parentId = entry.parentId ?? null;
    if (parentId !== null && !seen.has(parentId) && lastIndex.has(parentId)) forwardParents += 1;
    if (seen.has(entry.id)) duplicateIds += 1;
    seen.add(entry.id);
  }
  if (duplicateIds === 0 && forwardParents === 0) return { action: "noop", duplicateIds: 0, forwardParents: 0 };

  // Resolve every reference to an entry object (the latest earlier occurrence of that id) before any id changes.
  const latestSoFar = new Map<string, PiTreeEntry>();
  const resolvedParent = new Map<PiTreeEntry, PiTreeEntry | null | undefined>();
  const resolvedReference = new Map<PiTreeEntry, PiTreeEntry>();
  for (const entry of entries) {
    if (!isTreeEntry(entry)) continue;
    const parentId = entry.parentId ?? null;
    if (parentId === null) resolvedParent.set(entry, null);
    else if (latestSoFar.has(parentId)) resolvedParent.set(entry, latestSoFar.get(parentId));
    else if (lastIndex.has(parentId)) resolvedParent.set(entry, null); // names only a later entry: cut to the root
    else resolvedParent.set(entry, undefined); // an id not in the file: the last pass cuts it to the root when the file needs a repair; a file with no duplicate or forward parent is left alone
    const field = REFERENCE_FIELDS[entry.type];
    if (field) {
      const referenced = entry[field];
      const target = typeof referenced === "string" ? latestSoFar.get(referenced) : undefined;
      if (target) resolvedReference.set(entry, target);
    }
    latestSoFar.set(entry.id, entry);
  }

  // Every duplicate but the last gets a unique id in memory, numbered in file order (the same on every load). Each id's
  // numbering continues where it stopped, so an id repeated many times stays linear.
  const taken = new Set(lastIndex.keys());
  const nextSuffix = new Map<string, number>();
  entries.forEach((entry, index) => {
    if (!isTreeEntry(entry) || lastIndex.get(entry.id) === index) return;
    let n = nextSuffix.get(entry.id) ?? 1;
    let renamed = `${entry.id}~dup${n}`;
    while (taken.has(renamed)) {
      n += 1;
      renamed = `${entry.id}~dup${n}`;
    }
    nextSuffix.set(entry.id, n + 1);
    taken.add(renamed);
    entry.id = renamed;
  });

  // Rewrite the references from the resolved objects, then rebuild the indexes as Pi's _buildIndex does.
  for (const [entry, parent] of resolvedParent) {
    if (parent !== undefined) entry.parentId = parent === null ? null : parent.id;
  }
  for (const [entry, target] of resolvedReference) entry[REFERENCE_FIELDS[entry.type]!] = target.id;
  // Parents before children, for any file: a parent that isn't an entry earlier in the file is cut to the root. Pi never
  // writes one; a crafted file can (a reference to a name a renamed duplicate only now has, which would loop).
  const earlier = new Set<string>();
  for (const entry of entries) {
    if (!isTreeEntry(entry)) continue;
    const parentId = entry.parentId ?? null;
    if (parentId !== null && !earlier.has(parentId)) {
      entry.parentId = null;
      forwardParents += 1;
    }
    earlier.add(entry.id);
  }
  sm.byId.clear();
  sm.labelsById?.clear();
  sm.labelTimestampsById?.clear();
  sm.leafId = null;
  for (const entry of entries) {
    if (!isTreeEntry(entry)) continue;
    sm.byId.set(entry.id, entry);
    sm.leafId = entry.id;
    if (entry.type === "label" && typeof entry.targetId === "string") {
      if (entry.label) {
        sm.labelsById?.set(entry.targetId, entry.label);
        if (typeof entry.timestamp === "string") sm.labelTimestampsById?.set(entry.targetId, entry.timestamp);
      } else {
        sm.labelsById?.delete(entry.targetId);
        sm.labelTimestampsById?.delete(entry.targetId);
      }
    }
  }
  const file = sm.getSessionFile?.() ?? "(no file)";
  if (!warnedFiles.has(file)) {
    warnedFiles.add(file);
    // A short hash, not the path: the file name is the conversation's session key, which names the owner and the chat.
    const tag = createHash("sha256").update(file).digest("hex").slice(0, 12);
    console.warn(`[mindstone] [pi-session] repaired the session tree in memory: duplicateIds=${duplicateIds} forwardParents=${forwardParents} session=${tag} (the file is unchanged; repaired on each load, logged once per process; #521)`);
  }
  return { action: "repaired", duplicateIds, forwardParents };
}

/**
 * A `byId` that also counts reserved ids as taken: Pi's `generateId(this.byId)` checks `has`, so a reserved id is
 * never handed out. Lookups (`get`) and iteration see only the live entries.
 */
class ReservingIdMap<V> extends Map<string, V> {
  readonly reserved: Set<string>;
  constructor(entries: Iterable<[string, V]>, reserved: Set<string>) {
    super(entries);
    this.reserved = reserved;
  }
  override has(id: string): boolean {
    if (super.has(id)) return true;
    return this.reserved.has(id);
  }
}

/**
 * Keeps ids the resume cap dropped (still in the file) taken for id generation (#521). Replaces the session manager's
 * `byId` with one whose `has` also answers for them. Safe to call more than once: the reserved set grows.
 */
export function reservePiSessionIds(sessionManager: unknown, ids: Iterable<string>): number {
  const sm = sessionManager as PiSessionInternals;
  if (!(sm.byId instanceof Map)) return 0;
  const reserved = sm.byId instanceof ReservingIdMap ? (sm.byId.reserved as Set<string>) : new Set<string>();
  let added = 0;
  for (const id of ids) {
    if (typeof id === "string" && id && !reserved.has(id)) {
      reserved.add(id);
      added += 1;
    }
  }
  if (!(sm.byId instanceof ReservingIdMap)) sm.byId = new ReservingIdMap(sm.byId.entries(), reserved);
  return added;
}

/** `SessionManager.open` followed by the repair: use it wherever a Pi session file is loaded. */
export function openPiSessionManager<T>(open: () => T): T {
  const sessionManager = open();
  repairPiSessionTreeInMemory(sessionManager);
  return sessionManager;
}
