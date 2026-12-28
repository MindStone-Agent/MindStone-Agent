import { lstatSync, readdirSync } from "node:fs";
import { join } from "node:path";

/**
 * An agent's own folder, `<agentsDir>/<id>`, found by its exact name on disk (#391).
 *
 * Why a lookup at all: where a folder name's case doesn't matter (macOS and Windows by default, a Linux folder with
 * casefold on), the path `<agentsDir>/ua-x` opens a folder stored as `UA-X`, and realpath doesn't say so everywhere:
 * macOS and Windows return the stored name, but Linux's realpath(3) returns the name as it was given, even in a
 * casefold folder. A folder listing (readdir) gives each entry's stored name on every filesystem, so the agent's entry
 * is found by its name there, in three steps:
 *
 * - an entry named exactly `id` (byte for byte) is the agent's, unless the next rule refuses it;
 * - any other entry whose name is the same as `id` once both are put in one Unicode normalization form (NFC) and lower
 *   case refuses the lookup ("case_twin"), whether or not the exact entry is there as well. This is the rule on the
 *   listing alone (matchAgentFolderName): it covers ASCII case and normalization forms, so it holds even on a
 *   case-sensitive disk that holds both names. It is not a disk's own folding: macOS (APFS) and Linux casefold also
 *   treat "ß" as "ss", "ſ" as "s" and the ligatures "ﬀ", "ﬁ" and "ﬆ" as their letters, and Windows (NTFS) has its own
 *   table ("ı" as "i"). No table here tries to match those;
 * - with no entry named exactly `id` and no refusal from that rule, the disk itself is asked: `<agentsDir>/<id>` is
 *   looked up without following a link (lstat). Anything found there is an entry stored under another name that this
 *   disk treats as the same name, so the lookup refuses ("case_twin"). Nothing there (ENOENT, or ENAMETOOLONG) is "missing"; any other error is
 *   "unreadable". Only a single name is asked: "", ".", "..", and an `id` with "/", "\" or NUL in it are "missing".
 *
 * So the entry a caller opens or removes is the one named exactly `id`, or there is none: an entry that this disk
 * opens under `id` but that is stored under another name is refused, whatever folding the disk does. Two limits: the
 * listing and the lstat are two system calls, so an entry renamed between them can be missed (the host's data folder
 * is the trust boundary); and on HFS+, which stores names in a decomposed form (NFD), an `id` whose NFC form differs
 * from its NFD form is never listed exactly, so its folder is refused ("case_twin"): such a disk fails closed for it.
 *
 * A refusal is returned as a value, never thrown. The lookup is by name only: what the entry is (a folder, a link, a
 * file) and where it leads once links are followed stay the caller's to check, with its own lstat and realpath checks.
 * It is generic over (agentsDir, id), with no rule for one kind of agent in it, so any caller that keeps agents in one
 * folder by id can use it unchanged. Each lookup lists the whole agents folder; agentFolderIn does the same on a listing the caller already has.
 */
export type AgentFolderRefusal = "missing" | "case_twin" | "unreadable";

/** The agent's entry by its exact name (`path` is `<agentsDir>/<id>`), or why there is none to use. */
export type AgentFolderLookup = { ok: true; path: string } | { ok: false; reason: AgentFolderRefusal };

/**
 * A name in one normalization form (NFC), lower case: what the listing rule compares. It is not any disk's folding
 * (see the top of this file); it only decides which listings the rule refuses on its own.
 */
function foldedName(name: string): string {
  return name.normalize("NFC").toLowerCase();
}

/** Whether `id` is one name in a folder: not "", "." or "..", and no "/", "\" or NUL in it. */
function isOneName(id: string): boolean {
  return id !== "" && id !== "." && id !== ".." && !/[\\/\u0000]/.test(id);
}

/** The lookup's rule on a folder listing alone (pure): the names readdir gave, and the id to find among them. */
export function matchAgentFolderName(names: readonly string[], id: string): { ok: true } | { ok: false; reason: "missing" | "case_twin" } {
  // The exact-name requirement: only an entry named exactly `id` is the agent's.
  const exact = names.find((name) => name === id);
  // Every other entry with the same name in another case refuses, with or without the exact one.
  const key = foldedName(id);
  if (names.some((name) => name !== exact && foldedName(name) === key)) return { ok: false, reason: "case_twin" };
  if (exact === undefined) return { ok: false, reason: "missing" };
  return { ok: true };
}

/**
 * Find the agent's entry in `agentsDir` by its exact name (the rules at the top of this file). An agents folder that
 * isn't there is "missing" (nothing of that name); one that can't be listed is "unreadable". A caller that looks up
 * several ids in one folder lists it once and uses agentFolderIn.
 */
export function agentFolder(agentsDir: string, id: string): AgentFolderLookup {
  let names: string[];
  try {
    names = readdirSync(agentsDir);
  } catch (error) {
    return { ok: false, reason: (error as NodeJS.ErrnoException).code === "ENOENT" ? "missing" : "unreadable" };
  }
  return agentFolderIn(agentsDir, names, id);
}

/** The same lookup on a listing the caller already has (`names` is what readdirSync gave for `agentsDir`). */
export function agentFolderIn(agentsDir: string, names: readonly string[], id: string): AgentFolderLookup {
  const match = matchAgentFolderName(names, id);
  if (match.ok) return { ok: true, path: join(agentsDir, id) };
  if (match.reason === "case_twin" || !isOneName(id)) return match;
  // No entry is named exactly `id`: ask the disk. An entry it finds is stored under another name it treats as `id`.
  try {
    lstatSync(join(agentsDir, id));
    return { ok: false, reason: "case_twin" };
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    // ENAMETOOLONG: a name this disk can't store can't be stored under another spelling either.
    return { ok: false, reason: code === "ENOENT" || code === "ENAMETOOLONG" ? "missing" : "unreadable" };
  }
}
