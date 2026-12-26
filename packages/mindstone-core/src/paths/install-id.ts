import { lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * An item's install identity (design 5.1, "Grants follow the item"): a random id in a small file in the item's own
 * folder, written when the item is installed or created, which goes when the folder goes. A grant records it, and
 * applies only while the item's current id is the recorded one, so an item removed and made again under the same id
 * isn't granted until it is granted again.
 */
export const INSTALL_ID_FILE = ".mindstone-install.json";

// The 8-character minimum already refuses `builtin` (7 characters); readInstallId still names the value, so the rule
// holds if the minimum ever changes (a mutant that allows 7 characters and drops that check is killed by K4e).
const INSTALL_ID = /^[A-Za-z0-9_-]{8,128}$/;

/**
 * The install id in an item's folder: `{ "installId": "<id>" }` in `.mindstone-install.json`, read without following
 * links. Undefined when the file is missing, is a link or not a regular file, is larger than a small file, isn't that
 * JSON, or holds an id that isn't 8 to 128 letters, digits, hyphens and underscores. The value `builtin` is never
 * accepted from a file: that identity belongs only to skills that come from code.
 */
export function readInstallId(itemDir: string): string | undefined {
  const path = join(itemDir, INSTALL_ID_FILE);
  try {
    const stats = lstatSync(path);
    if (!stats.isFile() || stats.size > 4096) return undefined;
    const parsed: unknown = JSON.parse(readFileSync(path, "utf8"));
    const id = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as { installId?: unknown }).installId : undefined;
    return typeof id === "string" && INSTALL_ID.test(id) && id !== "builtin" ? id : undefined;
  } catch {
    return undefined;
  }
}

/** Whether the item's current install id is this recorded one. Fails closed: no recorded id, or none on the item, is no match. */
export function installIdMatches(itemDir: string, recorded: unknown): boolean {
  if (typeof recorded !== "string" || !INSTALL_ID.test(recorded)) return false;
  return readInstallId(itemDir) === recorded;
}
