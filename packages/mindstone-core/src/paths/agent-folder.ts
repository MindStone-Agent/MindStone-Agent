import { readdirSync } from "node:fs";
import { join } from "node:path";

/**
 * An agent's own folder, `<agentsDir>/<id>`, found by its exact name on disk (#391).
 *
 * Why a lookup at all: where a folder name's case doesn't matter (macOS and Windows by default, a Linux folder with
 * casefold on), the path `<agentsDir>/ua-x` opens a folder stored as `UA-X`, and realpath doesn't say so everywhere:
 * macOS and Windows return the stored name, but Linux's realpath(3) returns the name as it was given, even in a
 * casefold folder. A folder listing (readdir) gives each entry's stored name on every filesystem, so the agent's entry
 * is found by its name there:
 *
 * - an entry named exactly `id` is the agent's;
 * - any other entry whose name is the same in another case (or in another Unicode normalization form, which such
 *   disks treat as the same name too) refuses the lookup ("case_twin"), whether or not the exact entry is there as
 *   well, so the folder a caller opens or removes can never be another one's, on any disk;
 * - with neither, there is nothing of that name, in any case ("missing").
 *
 * A refusal is returned as a value, never thrown. The lookup is by name only: what the entry is (a folder, a link, a
 * file) and where it leads once links are followed stay the caller's to check, with its own lstat and realpath checks.
 * It is generic over (agentsDir, id), with no rule for one kind of agent in it, so any caller that keeps agents in one
 * folder by id can use it unchanged. An `id` with a "/" in it, ".", ".." or "" is never a listed entry, so it is
 * "missing".
 */
export type AgentFolderRefusal = "missing" | "case_twin" | "unreadable";

/** The agent's entry by its exact name (`path` is `<agentsDir>/<id>`), or why there is none to use. */
export type AgentFolderLookup = { ok: true; path: string } | { ok: false; reason: AgentFolderRefusal };

/** A name as a disk that ignores case compares it: one normalization form, lower case. */
function foldedName(name: string): string {
  return name.normalize("NFC").toLowerCase();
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
 * isn't there is "missing" (nothing of that name); one that can't be listed is "unreadable".
 */
export function agentFolder(agentsDir: string, id: string): AgentFolderLookup {
  let names: string[];
  try {
    names = readdirSync(agentsDir);
  } catch (error) {
    return { ok: false, reason: (error as NodeJS.ErrnoException).code === "ENOENT" ? "missing" : "unreadable" };
  }
  const match = matchAgentFolderName(names, id);
  return match.ok ? { ok: true, path: join(agentsDir, id) } : match;
}
