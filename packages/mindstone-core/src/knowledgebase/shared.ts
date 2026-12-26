import { lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, rmdirSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { KbDocumentError } from "./documents.js";
import { parseExternalSources } from "./sources.js";
import { KB_REEMBED_STATE_FILE, KB_VECTORS_FILE } from "./vectors.js";
import { knowledgebasesDirFromConfig } from "./load.js";
import { agentDataDir, isUserAgentStore } from "../paths/agent.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import type { MindStoneConfig } from "../config/types.js";

/**
 * The agent's own documents (#279): one shared knowledge base, `documents`,
 * in the knowledge bases folder, which the admin API fills with uploaded
 * documents. The first upload makes it. It is an ordinary shared knowledge
 * base on disk, so recall, `mindstone kb` and the knowledge base list treat
 * it as any other.
 *
 * Documents are written only into a knowledge base made of its own files:
 * the folder, its `kb.json`, its generated files, its `sources` folder and
 * everything under that must be real files and folders, with the folder
 * really inside the knowledge bases folder. A knowledge base with this id
 * that was made on the host is used as it is when it passes the same checks.
 */
export const SHARED_DOCUMENTS_KB = { id: "documents", name: "Documents" } as const;

/**
 * The folder the Documents knowledge base is in, for an agent store (#391, F6): the install's knowledge bases folder
 * (`knowledgebases.dir`, or `<dataDir>/knowledgebases`) for the default store, as today, and the User agent's own
 * `knowledgebases` folder for one. Only the Documents KB is per agent; every other KB stays the install's.
 */
export function documentsKbRoot(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): string {
  const resolved = paths ?? runtimePathsFromEnv();
  return isUserAgentStore(resolved) ? join(agentDataDir(resolved), "knowledgebases") : knowledgebasesDirFromConfig(config, resolved);
}

/**
 * A User agent's knowledge base among the gateway's in-flight KB jobs (#767): an ingest or a reindex of the same store's
 * KB holds this key, and one of another store's or of the install never does. The re-embed only checks it: it skips
 * that KB while the key is held, and never holds the key itself (the gateway keys that store's one re-embed job by it,
 * in its own queue). `storeKey` is the store's agentStoreKey (the agent's id); every key of a User store starts with it
 * and a "/", and no install or persona key does (those are `:shared/<kb>` and `<persona>/<kb>`, and no persona id
 * starts "ua-").
 */
export function userAgentKbJobKey(storeKey: string, kbId: string): string {
  return `${storeKey}/:documents/${kbId}`;
}

export type SharedDocumentsLocation = {
  /** The knowledge bases folder. */
  root: string;
  /** `<root>/documents`. */
  dir: string;
  /** Its `kb.json` names folder or URL sources (set up on the host): it reads text from outside its folder. */
  readsOutside: boolean;
};

const MAX_DEPTH = 16;
const MAX_CATALOG_BYTES = 1024 * 1024;

function refused(message: string): KbDocumentError {
  return new KbDocumentError(message, "invalid_knowledgebase", 422);
}

function isMissing(error: unknown): boolean {
  return (error as NodeJS.ErrnoException).code === "ENOENT";
}

/** A link anywhere under `sources/` (dot names are skipped, as the index skips them). */
function hasLinkUnder(dir: string, depth = 0): boolean {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (entry.name.startsWith(".")) continue;
    if (entry.isSymbolicLink()) return true;
    if (entry.isDirectory() && depth < MAX_DEPTH && hasLinkUnder(join(dir, entry.name), depth + 1)) return true;
  }
  return false;
}

/**
 * Where the `documents` knowledge base is, when there is one and it is made
 * of its own files; undefined when there is none yet. Nothing is created.
 * Refused, in plain words with no host path: a `documents` that is a link or
 * not a folder, or is there under another spelling; a `kb.json` that is a
 * link, can't be read or names another id; a generated file or `sources`
 * that is a link; a link under `sources`.
 */
export function locateSharedDocumentsKnowledgebase(kbRoot: string): SharedDocumentsLocation | undefined {
  const id = SHARED_DOCUMENTS_KB.id;
  let realRoot: string;
  try {
    if (!statSync(kbRoot).isDirectory()) throw refused("The knowledge bases folder is not a folder.");
    realRoot = realpathSync(kbRoot);
  } catch (error) {
    if (error instanceof KbDocumentError) throw error;
    if (isMissing(error)) return undefined;
    throw refused("The knowledge bases folder can't be read.");
  }
  const dir = join(kbRoot, id);
  let stats;
  try {
    stats = lstatSync(dir);
  } catch (error) {
    if (isMissing(error)) return undefined;
    throw refused(`The "${id}" knowledge base can't be read.`);
  }
  const notItsOwn = () => refused(`The "${id}" knowledge base is a link or not a folder. It must be a real folder, named exactly "${id}", inside the knowledge bases folder.`);
  if (stats.isSymbolicLink() || !stats.isDirectory()) throw notItsOwn();
  try {
    // A file system that ignores case finds "Documents" under this name too.
    if (!readdirSync(kbRoot).includes(id) || realpathSync(dir) !== join(realRoot, id)) throw notItsOwn();
  } catch (error) {
    throw error instanceof KbDocumentError ? error : notItsOwn();
  }
  for (const name of ["kb.json", "index.json", KB_VECTORS_FILE, KB_REEMBED_STATE_FILE, "sources"]) {
    let entry;
    try {
      entry = lstatSync(join(dir, name));
    } catch {
      continue;
    }
    if (entry.isSymbolicLink()) throw refused(`${name} in the "${id}" knowledge base is a link. Documents can be added only to a knowledge base made of its own files.`);
  }
  const unreadable = () => refused(`The "${id}" knowledge base's kb.json can't be read.`);
  let catalog: Record<string, unknown>;
  try {
    const entry = lstatSync(join(dir, "kb.json"));
    if (!entry.isFile() || entry.size > MAX_CATALOG_BYTES) throw unreadable();
    const parsed: unknown = JSON.parse(readFileSync(join(dir, "kb.json"), "utf-8"));
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw unreadable();
    catalog = parsed as Record<string, unknown>;
  } catch {
    throw unreadable();
  }
  if (catalog.id !== undefined && catalog.id !== id) throw refused(`The "${id}" knowledge base's kb.json names another id. Correct it on the host.`);
  try {
    const sources = lstatSync(join(dir, "sources"));
    if (sources.isDirectory() && hasLinkUnder(join(dir, "sources"))) {
      throw refused(`A file or folder under sources/ in the "${id}" knowledge base is a link. Documents can be added only to a knowledge base made of its own files.`);
    }
  } catch (error) {
    if (error instanceof KbDocumentError) throw error;
    if (!isMissing(error)) throw refused(`The "${id}" knowledge base's sources folder can't be read.`);
  }
  return { root: kbRoot, dir, readsOutside: parseExternalSources(catalog.externalSources).length > 0 };
}

/** A staging folder's name, as `mkdtemp` makes it, and how old one is before it counts as left behind. */
const STAGING_NAME = /^\.staging-[A-Za-z0-9]{6}$/;
const STAGING_STALE_MS = 5 * 60_000;

/**
 * Staging folders a stopped gateway left in the knowledge bases folder:
 * removed when older than STAGING_STALE_MS. Only real folders under the exact
 * staging name; a link is never followed or removed. The caller holds the
 * admin write lock, and a first upload takes far less than that long.
 */
function removeStaleStagingFolders(kbRoot: string, now = Date.now()): void {
  let names: string[];
  try {
    names = readdirSync(kbRoot);
  } catch {
    return;
  }
  for (const name of names) {
    if (!STAGING_NAME.test(name)) continue;
    const path = join(kbRoot, name);
    try {
      const stats = lstatSync(path);
      if (stats.isSymbolicLink() || !stats.isDirectory() || now - stats.mtimeMs < STAGING_STALE_MS) continue;
      rmSync(path, { recursive: true, force: true });
    } catch {
      // Gone already, or not ours to remove: left as it is.
    }
  }
}

/**
 * A new `documents` knowledge base, made beside its place first: a `kb.json`
 * and an empty `sources/` in a staging folder (a dot folder, which nothing
 * lists or recalls). The caller stores the first document in `dir`, then
 * `commit` moves the folder into place, so the knowledge base appears with
 * its document in it. `discard` removes the staging folder, and the knowledge
 * bases folder too when this call made it, so a refused first upload leaves
 * nothing behind. The caller has checked that there is no `documents` yet.
 */
export function stageSharedDocumentsKnowledgebase(kbRoot: string): { dir: string; commit: () => SharedDocumentsLocation; discard: () => void } {
  const id = SHARED_DOCUMENTS_KB.id;
  const failed = () => new KbDocumentError("the knowledge base could not be created (is the knowledge bases folder read-only?)", "store_failed", 409);
  let madeRoot = false;
  let staging: string;
  try {
    // As the folders beside it are made (personas, workflows): with the process's own mode.
    madeRoot = mkdirSync(kbRoot, { recursive: true }) !== undefined;
    if (!statSync(kbRoot).isDirectory()) throw failed();
    removeStaleStagingFolders(kbRoot);
    staging = mkdtempSync(join(kbRoot, ".staging-"));
  } catch {
    throw failed();
  }
  const discard = () => {
    rmSync(staging, { recursive: true, force: true });
    if (!madeRoot) return;
    try {
      // Only when it is still empty.
      rmdirSync(kbRoot);
    } catch {
      // Something else is in it by now: it stays.
    }
  };
  try {
    writeFileSync(join(staging, "kb.json"), `${JSON.stringify({ id, name: SHARED_DOCUMENTS_KB.name, version: "1" }, null, 2)}\n`, { flag: "wx" });
    mkdirSync(join(staging, "sources"));
  } catch {
    discard();
    throw failed();
  }
  return {
    dir: staging,
    commit: () => {
      const dir = join(kbRoot, id);
      try {
        // Onto nothing: a `documents` that appeared meanwhile, with anything in it, is never replaced.
        renameSync(staging, dir);
      } catch {
        throw failed();
      }
      return { root: kbRoot, dir, readsOutside: false };
    },
    discard,
  };
}
