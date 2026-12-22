import { type Stats, closeSync, constants, fsyncSync, lstatSync, mkdirSync, openSync, readdirSync, readSync, realpathSync, renameSync, rmSync, unlinkSync, writeSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { basename, dirname, join } from "node:path";
import { withFileLock } from "../channels/file-lock.js";
import { agentFolder } from "./agent-folder.js";
import { USER_AGENT_ID, USER_AGENT_ID_PREFIX, USER_AGENT_INDEX_VERSION, userAgentIndexEntries, userAgentIndexPath, type UserAgentRecord } from "./agent.js";

/**
 * Writing the User agent index and making and removing a User agent's folder (#391, MULTI_USER_AGENTS_DESIGN.md §4.2,
 * §4.3). The reader is agent.ts (readUserAgentIndex); this file is the only writer.
 *
 * - The agents folder, `<dataDir>/agents`, is made here (mode 0700) and must be a real folder at its own place: not a
 *   link, and `<real dataDir>/agents` once links are followed. Anything else is refused before a byte is written.
 * - The index is read and written under one lock file (`index.json.lock`, the approvals store's lock), as one
 *   synchronous section, so nothing in this process runs between a check and the write that depends on it, and a writer
 *   in another process waits. It is written whole to a new temp file (created, never opened through a link, mode 0600)
 *   and renamed over `index.json`. An `index.json` that is a link or not a regular file is refused, never followed.
 * - Every write is version 2. A version 1 file's entries are carried forward with the version 1 meaning (no model of
 *   their own, so the install's routing.defaultModel; Ranked Recall on), and an entry the reader leaves out is kept
 *   as it is, so a write never drops what it doesn't understand. A file in a version this build doesn't write, or
 *   that isn't JSON, is refused, never replaced.
 * - A new agent's folder is made with `mkdir` (no `recursive`, so it fails if anything is in its place), then checked
 *   to be `<real agents folder>/<id>`, and its IDENTITY.md and USER.md are created with O_EXCL and O_NOFOLLOW.
 * - An agent's folder is found by its exact name in the agents folder (agentFolder, agent-folder.ts) before it is
 *   used, written into or removed: an entry stored under another name (another case, or a spelling this disk treats as
 *   the same name) is never taken for it. A create that fails after its mkdir and before its record is written removes the folder it
 *   made (removeNewAgentFolder); a failed index write leaves it for the doctor.
 */

/** Why a write to the agents folder was refused. The message names no path. */
export type UserAgentStoreErrorCode = "agents_folder_unsafe" | "index_unsafe" | "index_unreadable" | "folder_unsafe" | "no_free_id" | "identity_unwritable";

export class UserAgentStoreError extends Error {
  readonly code: UserAgentStoreErrorCode;
  constructor(code: UserAgentStoreErrorCode) {
    super(
      code === "agents_folder_unsafe"
        ? "the agents folder isn't a real folder inside the data folder"
        : code === "index_unsafe"
          ? "the agent index isn't a regular file (a link, or something else)"
          : code === "index_unreadable"
            ? "the agent index isn't a version 1 or 2 index this build can rewrite"
            : code === "folder_unsafe"
              ? "a new agent's folder isn't where its id says"
              : code === "identity_unwritable"
                ? "an agent's IDENTITY.md couldn't be written"
                : "no free agent id was found",
    );
    this.name = "UserAgentStoreError";
    this.code = code;
  }
}

/** A new agent id's random part: 12 lower-case letters and digits (about 62 bits). */
export const USER_AGENT_NEW_ID_CHARS = 12;
const ID_ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789";

/** A random User agent id, `ua-` and USER_AGENT_NEW_ID_CHARS letters and digits (unbiased: bytes past 251 are redrawn). */
export function randomUserAgentId(): string {
  let id = "";
  while (id.length < USER_AGENT_NEW_ID_CHARS) {
    for (const byte of randomBytes(USER_AGENT_NEW_ID_CHARS * 2)) {
      if (byte < 252 && id.length < USER_AGENT_NEW_ID_CHARS) id += ID_ALPHABET[byte % 36];
    }
  }
  return `${USER_AGENT_ID_PREFIX}${id}`;
}

/**
 * The agents folder, `<dataDir>/agents`, made (mode 0700) when it isn't there yet. Refused (UserAgentStoreError
 * "agents_folder_unsafe") when it is a link, isn't a folder, or isn't `<real dataDir>/agents` once links are followed.
 */
export function userAgentsFolder(dataDir: string): string {
  const agentsDir = join(dataDir, "agents");
  try {
    lstatSync(agentsDir);
  } catch {
    mkdirSync(dataDir, { recursive: true });
    try {
      mkdirSync(agentsDir, { mode: 0o700 });
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
    }
  }
  let real: string;
  try {
    if (!lstatSync(agentsDir).isDirectory()) throw new UserAgentStoreError("agents_folder_unsafe");
    real = realpathSync.native(agentsDir);
  } catch (error) {
    if (error instanceof UserAgentStoreError) throw error;
    throw new UserAgentStoreError("agents_folder_unsafe");
  }
  if (real !== join(realpathSync.native(dataDir), "agents")) throw new UserAgentStoreError("agents_folder_unsafe");
  return agentsDir;
}

/** The index as the writer holds it: the checked records, and every entry as it will be written (version 2). */
export type UserAgentIndexDraft = {
  /** The entries that pass every check (readUserAgentIndex's view of the file). */
  readonly agents: readonly UserAgentRecord[];
  /** Removals that started and haven't finished: still their owner's, and still counted toward the cap. */
  readonly removing: ReadonlyArray<{ id: string; ownerKey: string; name: string }>;
  /** Every entry as it will be written; one the reader leaves out is kept as it is. */
  entries: unknown[];
};

/** A record as it is written in version 2: the §4.2 fields, the empty #395/#397/#398 lists included. */
export function userAgentIndexEntry(record: UserAgentRecord): Record<string, unknown> {
  return {
    id: record.id,
    ownerKey: record.ownerKey,
    name: record.name,
    description: record.description,
    model: record.model,
    rankedRecall: record.rankedRecall,
    enabledPersonas: [],
    skills: [],
    sandbox: null,
    createdAt: record.createdAt,
    updatedAt: record.updatedAt ?? record.createdAt,
  };
}

const INDEX_MAX_BYTES = 8 * 1024 * 1024;

/** The index file's text, opened without following a link; undefined when there is none. */
function readIndexText(path: string): string | undefined {
  let isFile: boolean;
  try {
    isFile = lstatSync(path).isFile();
  } catch {
    return undefined;
  }
  let fd: number;
  try {
    if (!isFile) throw new UserAgentStoreError("index_unsafe");
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  } catch {
    throw new UserAgentStoreError("index_unsafe");
  }
  try {
    const chunks: Buffer[] = [];
    let total = 0;
    for (;;) {
      const chunk = Buffer.alloc(64 * 1024);
      const read = readSync(fd, chunk, 0, chunk.length, null);
      if (read === 0) break;
      total += read;
      if (total > INDEX_MAX_BYTES) throw new UserAgentStoreError("index_unreadable");
      chunks.push(chunk.subarray(0, read));
    }
    return Buffer.concat(chunks).toString("utf-8");
  } finally {
    closeSync(fd);
  }
}

/** A version 1 entry the reader accepts, as version 2 with the version 1 meaning: no model of its own, Ranked Recall on. */
function carriedFromVersion1(raw: unknown, accepted: ReadonlySet<string>): unknown {
  const entry = raw as Record<string, unknown> | null;
  if (!entry || typeof entry !== "object" || Array.isArray(entry) || typeof entry.id !== "string" || !accepted.has(entry.id)) return raw;
  return { ...entry, description: "", model: null, rankedRecall: true, enabledPersonas: [], skills: [], sandbox: null, updatedAt: typeof entry.updatedAt === "string" ? entry.updatedAt : entry.createdAt };
}

/** Write the index whole: a new temp file beside it (O_EXCL, O_NOFOLLOW, 0600), then renamed over index.json. */
function writeIndexFile(agentsDir: string, target: string, entries: unknown[]): void {
  const temp = join(agentsDir, `.index.json.tmp-${randomBytes(6).toString("hex")}`);
  const fd = openSync(temp, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
  try {
    writeSync(fd, `${JSON.stringify({ version: USER_AGENT_INDEX_VERSION, agents: entries }, null, 2)}\n`);
    fsyncSync(fd);
  } catch (error) {
    closeSync(fd);
    unlinkSync(temp);
    throw error;
  }
  closeSync(fd);
  try {
    renameSync(temp, target);
  } catch (error) {
    unlinkSync(temp);
    throw error;
  }
}

/**
 * Read, change and write the index under its lock (the rules at the top of this file). `change` gets the checked
 * records and the entries to write, and returns its result and whether to write. Synchronous: no other work in this
 * process runs inside it. Throws UserAgentStoreError for an unsafe folder or index, and the lock's own error when the
 * lock can't be had in time.
 */
export function updateUserAgentIndex<T>(dataDir: string, change: (draft: UserAgentIndexDraft) => { result: T; write: boolean }): T {
  const agentsDir = userAgentsFolder(dataDir);
  const path = userAgentIndexPath(dataDir);
  return withFileLock(`${path}.lock`, "the agent index", () => {
    const text = readIndexText(path);
    let parsed: unknown = { version: USER_AGENT_INDEX_VERSION, agents: [] };
    if (text !== undefined) {
      try {
        parsed = JSON.parse(text);
      } catch {
        throw new UserAgentStoreError("index_unreadable");
      }
    }
    const file = parsed as { version?: unknown; agents?: unknown } | null;
    if (!file || typeof file !== "object" || Array.isArray(file) || (file.version !== 1 && file.version !== 2) || !Array.isArray(file.agents)) throw new UserAgentStoreError("index_unreadable");
    const { agents, removing } = userAgentIndexEntries(file);
    const accepted = new Set(agents.map((agent) => agent.id));
    const entries = file.version === 1 ? file.agents.map((raw) => carriedFromVersion1(raw, accepted)) : [...file.agents];
    const draft: UserAgentIndexDraft = { agents, removing, entries };
    const { result, write } = change(draft);
    if (write) writeIndexFile(agentsDir, path, draft.entries);
    return result;
  });
}

/** Every id the index names, in lower case, whatever the entry's other fields (a new id must differ from each). */
function indexIds(entries: readonly unknown[]): Set<string> {
  const ids = new Set<string>();
  for (const raw of entries) {
    const id = (raw as { id?: unknown } | null)?.id;
    if (typeof id === "string") ids.add(id.toLowerCase());
  }
  return ids;
}

/** Whether a new id is free: not an agent id in the config, not in the index, and nothing of that name in the agents folder (any case, any kind). */
function idIsFree(id: string, agentsDir: string, configAgentIds: readonly string[], inIndex: ReadonlySet<string>): boolean {
  if (configAgentIds.some((key) => key.toLowerCase() === id)) return false;
  if (inIndex.has(id)) return false;
  // Every entry of the folder, of any kind (a dangling link too), in any case: only "missing" is free.
  const found = agentFolder(agentsDir, id);
  return !found.ok && found.reason === "missing";
}

function writeNewFile(path: string, text: string): void {
  const fd = openSync(path, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
  try {
    writeSync(fd, text);
  } finally {
    closeSync(fd);
  }
}

/** A new User agent's IDENTITY.md: its name as the title, then what it is for. */
export function userAgentIdentityText(name: string, description: string): string {
  return description ? `# ${name}\n\n${description}\n` : `# ${name}\n`;
}

export type CreateUserAgentInput = {
  ownerKey: string;
  name: string;
  description: string;
  model: string;
  rankedRecall: boolean;
  /** The most agents one owner may have (multiUser.maxAgentsPerUser). */
  maxPerOwner: number;
  /** Agent ids the config uses (`agents` keys and routing.defaultAgentId): a new id is never one of them, in any case. */
  configAgentIds: readonly string[];
  now?: string;
  /** Tests only: where new ids come from. */
  newId?: () => string;
};

export type CreateUserAgentResult =
  | { ok: true; record: UserAgentRecord }
  | { ok: false; code: "limit_reached"; count: number }
  | { ok: false; code: "name_taken" }
  /** The record wouldn't read back (its model isn't `provider/model`, say): nothing is made. */
  | { ok: false; code: "record_invalid" };

/** Names compared as an owner reads them: trimmed, compatibility forms folded, any case. */
export function userAgentNameKey(name: string): string {
  return name.trim().normalize("NFKC").toLowerCase();
}

/**
 * Make a User agent (§4.3), under the index lock: the owner's cap and name are checked against the index as it is now,
 * then a free id is chosen, its folder made and confined, IDENTITY.md and USER.md created, and the record written
 * last, so an agent that is half made is never listed. A folder made here is removed again if anything fails before the record is written; a failed index write leaves it for the doctor (multiUser.unlistedFolders).
 */
export function createUserAgent(dataDir: string, input: CreateUserAgentInput): CreateUserAgentResult {
  return updateUserAgentIndex(dataDir, (draft): { result: CreateUserAgentResult; write: boolean } => {
    // The writer never writes an entry its own reader would leave out (it would be made but never listed or counted).
    const probe = userAgentIndexEntries({ version: USER_AGENT_INDEX_VERSION, agents: [userAgentIndexEntry({ id: "ua-check", ownerKey: input.ownerKey, name: input.name, description: input.description, model: input.model, rankedRecall: input.rankedRecall, createdAt: input.now ?? new Date().toISOString() })] });
    if (probe.agents.length !== 1) return { result: { ok: false, code: "record_invalid" }, write: false };
    const owned = draft.agents.filter((agent) => agent.ownerKey === input.ownerKey);
    // An agent whose removal hasn't finished still counts (its files are still there).
    const count = owned.length + draft.removing.filter((entry) => entry.ownerKey === input.ownerKey).length;
    if (count >= input.maxPerOwner) return { result: { ok: false, code: "limit_reached", count }, write: false };
    if (owned.some((agent) => userAgentNameKey(agent.name) === userAgentNameKey(input.name))) return { result: { ok: false, code: "name_taken" }, write: false };
    const agentsDir = join(dataDir, "agents");
    const inIndex = indexIds(draft.entries);
    const next = input.newId ?? randomUserAgentId;
    let id: string | undefined;
    for (let attempt = 0; attempt < 32 && !id; attempt += 1) {
      const candidate = next();
      if (USER_AGENT_ID.test(candidate) && idIsFree(candidate, agentsDir, input.configAgentIds, inIndex)) id = candidate;
    }
    if (!id) throw new UserAgentStoreError("no_free_id");
    const agentRoot = join(agentsDir, id);
    mkdirSync(agentRoot, { mode: 0o700 });
    const made = lstatSync(agentRoot);
    try {
      if (!agentFolder(agentsDir, id).ok || realpathSync.native(agentRoot) !== join(realpathSync.native(agentsDir), id)) throw new UserAgentStoreError("folder_unsafe");
      writeNewFile(join(agentRoot, "IDENTITY.md"), userAgentIdentityText(input.name, input.description));
      writeNewFile(join(agentRoot, "USER.md"), "");
      const at = input.now ?? new Date().toISOString();
      const record: UserAgentRecord = { id, ownerKey: input.ownerKey, name: input.name, description: input.description, model: input.model, rankedRecall: input.rankedRecall, createdAt: at, updatedAt: at };
      draft.entries.push(userAgentIndexEntry(record));
      return { result: { ok: true, record }, write: true };
    } catch (error) {
      removeNewAgentFolder(agentsDir, agentRoot, made);
      throw error;
    }
  });
}

/**
 * The cleanup of a create that failed after its mkdir: the folder made there is removed. The mkdir was not recursive,
 * so it proved that nothing of that exact name was there, and the folder is removed even when the exact-name lookup
 * would refuse it now (an entry of another case added since, say): removeUserAgentFolder would leave it. Still only a
 * real folder (lstat, never a link) that is the one the mkdir made (same inode and device) and whose parent, once links are followed, is the agents folder. Best effort: the
 * create's own error is what the caller gets.
 */
function removeNewAgentFolder(agentsDir: string, agentRoot: string, made: Stats): void {
  try {
    // Only the folder this create's own mkdir made (same inode and device), never one put there since.
    const now = lstatSync(agentRoot);
    if (!(now.isDirectory() && now.ino === made.ino && now.dev === made.dev)) return;
    if (dirname(realpathSync.native(agentRoot)) !== realpathSync.native(agentsDir)) return;
    rmSync(agentRoot, { recursive: true, force: true });
  } catch {
    // Left for the doctor (a folder with a User agent's id and no record).
  }
}

/**
 * Remove a User agent's folder, `<dataDir>/agents/<id>`, and nothing else. It is found by its exact name first
 * (agentFolder): nothing is removed when the agents folder has an entry of that name in another case, so neither a
 * folder nor a link of another case is ever taken for it, whatever realpath returns on this disk. Then a link in its
 * place is removed as a link (never followed); a folder only when it is `<real agents folder>/<id>` once links are
 * followed. Returns whether anything was removed. The id must be a User agent id.
 */
export function removeUserAgentFolder(dataDir: string, id: string): boolean {
  if (!USER_AGENT_ID.test(id)) return false;
  const agentsDir = join(dataDir, "agents");
  const agentRoot = join(agentsDir, id);
  if (!agentFolder(agentsDir, id).ok) return false; // remove: before the lstat and the link branch
  let stat;
  try {
    stat = lstatSync(agentRoot);
  } catch {
    return false;
  }
  if (!stat.isDirectory()) {
    unlinkSync(agentRoot);
    return true;
  }
  try {
    if (realpathSync.native(agentRoot) !== join(realpathSync.native(agentsDir), id)) return false;
  } catch {
    return false;
  }
  rmSync(agentRoot, { recursive: true, force: true });
  return true;
}

/**
 * Write a User agent's IDENTITY.md whole from its name and purpose (userAgentIdentityText), to a new temp file in the
 * agent's folder (found by its exact name first, agentFolder; O_EXCL, O_NOFOLLOW) renamed over it, so a link in its
 * place is replaced, never followed. A User agent's identity is its name and purpose (identity formation is off for
 * it), so a change to either rewrites it.
 */
export function writeUserAgentIdentity(agentRoot: string, name: string, description: string): void {
  // The agent's folder by its exact name (agentFolder): never a folder of another case.
  if (!agentFolder(dirname(agentRoot), basename(agentRoot)).ok) throw new UserAgentStoreError("folder_unsafe");
  const temp = join(agentRoot, `.IDENTITY.md.tmp-${randomBytes(6).toString("hex")}`);
  writeNewFile(temp, userAgentIdentityText(name, description));
  try {
    renameSync(temp, join(agentRoot, "IDENTITY.md"));
  } catch (error) {
    unlinkSync(temp);
    throw error;
  }
}

/**
 * Folders under `<dataDir>/agents` with a User agent's id that the index doesn't list (the doctor's warning): left by
 * a removal that couldn't finish, or by a turn that resolved its store just before its agent was removed.
 */
export function unlistedUserAgentFolders(dataDir: string, listed: ReadonlySet<string>): string[] {
  let names: string[];
  try {
    names = readdirSync(join(dataDir, "agents"));
  } catch {
    return [];
  }
  return names.filter((name) => USER_AGENT_ID.test(name) && !listed.has(name)).sort();
}

/** The cap when `multiUser.maxAgentsPerUser` isn't set (design Q5), and the highest it may be set to. */
export const DEFAULT_MAX_AGENTS_PER_USER = 5;
export const MAX_AGENTS_PER_USER_LIMIT = 1000;

/** The most agents one owner may create (`multiUser.maxAgentsPerUser`, set on the gateway host): 5 unless set to a valid number. */
export function maxAgentsPerUser(config: { multiUser?: { maxAgentsPerUser?: unknown } } | undefined): number {
  const value = config?.multiUser?.maxAgentsPerUser;
  return typeof value === "number" && Number.isInteger(value) && value >= 1 && value <= MAX_AGENTS_PER_USER_LIMIT ? value : DEFAULT_MAX_AGENTS_PER_USER;
}
