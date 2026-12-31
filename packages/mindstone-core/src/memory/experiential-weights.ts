/**
 * Experiential weighting (#188, #199 part 1): writing the fields SCRI ranking reads.
 *
 * The ranker (scri-ranking.ts) reads six fields from a memory's metadata: `hits` (log1p, capped low),
 * `prevented` (3:1 bounded saturation), `last_applied` (recency, with `half_life_days`, default 30),
 * `critical` and `evergreen`. Before this module nothing wrote any of them. Here:
 *
 * - **A use** gives `hits` +1 and `last_applied` = now. A use is one of, and only these (never model-written text):
 *   1. the agent called `mindstone_memory_read` on the memory, in any turn (injected or found by search);
 *   2. the agent called `memory_feedback` with outcome helped (a typed tool on the owner's own Console turns);
 *   3. the opt-in decision model (memory.experientialWeighting.enabled) answered both `used` and `depended` with a
 *      certain yes.
 *   All three share one cap: at most one bump per memory per conversation per UTC day (useCapKey), so a read loop,
 *   repeated recall or repeated calls can't inflate a memory.
 * - **The agent's "prevented"** (`memory_feedback` outcome prevented) gives `prevented` +1 and `last_applied` = now, at
 *   most once per memory per conversation per UTC day (preventedCapKey).
 * - **The owner's settings** (POST /admin/memory/settings): `critical`, `evergreen` and `half_life_days` on their own
 *   memories.
 * - **The owner's own helped and prevented** (POST /admin/memory/feedback and its User-agent twin, a person's click, no
 *   tool): `hits` +1 or `prevented` +1 and `last_applied` = now, under the owner's own caps (recordOwnerFeedback).
 *
 * Where the fields live (one place per store; the ranker reads that place live at auto-recall, see
 * `overlayExperientialFields`):
 * - A memory file (`memory:`, `learned:` including the agent's own saves, `journal:`): its front matter, rewritten
 *   atomically (temp file and rename, mode kept), only the six keys' top-level lines; the body is byte-identical.
 * - A transcript chunk (`transcript:`) and a configured local document: the sidecar `<dataDir>/memory-weights/state.json`
 *   (0600), which also holds every memory's cap keys (hashed conversation and day; never text).
 * - LOG.md (`log:`), the memory index (MEMORY.md) and knowledge-base sources: not weighted. LOG.md is append-only and KB sources are
 *   documents, not memories; their metadata never carries these keys, so the ranker reads them as absent (0).
 *
 * Ownership ("owner" is the memory's owner, not any admin): a chat-derived memory (a learned memory, a transcript
 * chunk) belongs to the person whose conversation it came from, read from its session key
 * (`agent:console:console:<user>:<conversation>`; any other owner session key is the install owner's own, which no
 * Console user can act on through the admin API). A shared memory file or local document belongs to the install and
 * follows the store's existing rule: any Console admin may edit memory files, so any admin may weight one.
 *
 * Every field change is one line of `<dataDir>/logs/memory-weights.jsonl` (0600): the memory id (and chunk id),
 * each changed field's delta or new value and total, the source (owner | agent | auto), the time, the turn id when there is
 * one, and for an automatic change its reason code and, from the decision model, the answers' labels and
 * probabilities and the Definition's hash. Never chat, memory or reply text.
 */
import { appendFileSync, chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from "node:fs";
import { createHash, randomBytes } from "node:crypto";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";
import type { MindStoneConfig } from "../config/index.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { agentDataDir, isUserAgentStore } from "../paths/agent.js";
import { discoverFileMemoryDocuments, fileMemoryDirectory, parseMarkdown } from "./file-memory.js";
import { lookupSqliteMemorySource } from "./sqlite-memory.js";
import type { MemoryDocument, MemoryHit } from "./types.js";

/** The fields the ranker reads, by their front-matter names. */
export const EXPERIENTIAL_FIELDS = ["hits", "prevented", "last_applied", "critical", "evergreen", "half_life_days"] as const;
export type ExperientialField = (typeof EXPERIENTIAL_FIELDS)[number];
export type ExperientialFields = { hits?: number; prevented?: number; last_applied?: string; critical?: boolean; evergreen?: boolean; half_life_days?: number };

/** half_life_days the owner may set: whole days. */
export const HALF_LIFE_DAYS_MIN = 1;
export const HALF_LIFE_DAYS_MAX = 3650;
/** Use-cap keys older than this many days are pruned from the sidecar. */
const CAP_KEEP_DAYS = 3;

/**
 * owner: the memory's owner (their settings, or their own helped and prevented); agent: the agent's memory_feedback
 * tool; auto: a memory read or the decision model.
 */
export type WeightSource = "owner" | "agent" | "auto";
/** Why an automatic change was made. */
export type AutoUseReason = "memory_read" | "decision_used_and_depended";
/** Which of the owner's own marks made a change (#188). */
export type OwnerFeedbackReason = "owner_helped" | "owner_prevented";
/** Why a change was made, when the log line says: an automatic use, or the owner's own mark. */
export type WeightReason = AutoUseReason | OwnerFeedbackReason;

export function experientialStatePath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(agentDataDir(paths), "memory-weights", "state.json");
}

export function experientialLogPath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(agentDataDir(paths), "logs", "memory-weights.jsonl");
}

// --- Ownership -------------------------------------------------------------------------------------------------

/**
 * A Console session key's user or conversation part, exactly as the gateway writes it (consoleConversationSessionKey):
 * URI-encoded, or hashed when the encoded form is over 64 characters.
 */
export function consoleSessionKeyPart(value: string): string {
  const encoded = encodeURIComponent(value);
  return encoded.length > 64 ? `h-${createHash("sha256").update(value).digest("hex").slice(0, 32)}` : encoded;
}

/** The owner key of a Console user, as the admin API's x-mindstone-user-id names them. */
export function consoleUserOwnerKey(userId: string): string {
  return `console:${consoleSessionKeyPart(userId)}`;
}

/** The install owner's own sessions (the CLI, webchat, REST, an owner's connector messages): no Console user. */
export const INSTALL_OWNER_KEY = "install-owner";

/**
 * Whose conversation a session key is: `console:<user part>` for a Console conversation, `non-owner:<part>` for a
 * Console user who is not an admin, the install owner otherwise. In a User agent's store (#391) every session is its
 * owner's, so its keys (`user:...`) read as the store's own owner, the install owner key, as its turns' caller key does. Undefined with no session key (owner unknown: no one
 * may act on it). A delegated child's key (`<parent>:mindstone-delegate:<id>`) is its parent's.
 */
export function memoryOwnerKeyOfSession(sessionKey: string | undefined): string | undefined {
  if (typeof sessionKey !== "string" || !sessionKey.trim()) return undefined;
  const parts = sessionKey.split(":");
  if (parts.length >= 5 && parts[0] === "agent" && parts[1] === "console" && parts[2] === "console" && parts[3]) {
    const user = parts[3];
    return user.startsWith("non-owner%3A") ? `non-owner:${user.slice("non-owner%3A".length)}` : `console:${user}`;
  }
  return INSTALL_OWNER_KEY;
}

export type WeightableMemory = {
  /** The memory's id (a source id, never a chunk id). */
  memoryId: string;
  /** shared: a memory file or local document of the install; chat: from one person's conversation. */
  class: "shared" | "chat";
  /** chat: whose conversation it came from (undefined: unknown, no one may act on it). */
  ownerKey?: string;
  /** Where its fields live. */
  store: "frontmatter" | "sidecar";
  /** frontmatter: the file. */
  path?: string;
};

/**
 * The caller's owner key for weighting, from what the gateway trusts about the caller, never from a session key a
 * request could name: a Console admin's turn or request (the forwarded user id with the admin role) is that user's;
 * every other caller (the service token, the CLI, REST, RPC, a connector) is the install owner.
 */
export function weightingCallerKey(consoleUserId: string | undefined): string {
  return typeof consoleUserId === "string" && consoleUserId.trim() ? consoleUserOwnerKey(consoleUserId) : INSTALL_OWNER_KEY;
}

/**
 * Whether this caller's turn may change this memory's weights (a read, memory_feedback, the use check): a shared
 * memory, or a chat-derived one whose owner is exactly the caller (a Console user's own conversations; the install
 * owner's own sessions for the install owner).
 */
export function mayWeighMemory(memory: WeightableMemory, callerKey: string | undefined): boolean {
  if (memory.class === "shared") return true;
  return callerKey !== undefined && memory.ownerKey !== undefined && memory.ownerKey === callerKey;
}

/**
 * Whether an admin may see or manage this memory through the admin API (its weights view, its settings, the learned
 * list and undo): a shared memory; a chat-derived memory of their own conversations; or one of the install's (the
 * install owner's sessions, or a learned memory with no session recorded), which every admin sees.
 */
export function adminMayManageMemory(memory: WeightableMemory, viewerKey: string | undefined): boolean {
  if (memory.class === "shared") return true;
  if (memory.ownerKey === INSTALL_OWNER_KEY) return true;
  return viewerKey !== undefined && memory.ownerKey !== undefined && memory.ownerKey === viewerKey;
}

/** The owner of a learned memory from its recorded session key: the install's when it has none. */
export function learnedMemoryOwnerKey(sessionKey: string | undefined): string {
  return memoryOwnerKeyOfSession(sessionKey) ?? INSTALL_OWNER_KEY;
}

/** The marker of a delegated child's session key (`<parent>:mindstone-delegate:<id>`; sqlite-memory.ts). */
const DELEGATE_MARKER = ":mindstone-delegate:";

/** The conversation a cap counts in: a delegated child's session key is its parent's conversation. */
export function weightingConversationKey(sessionKey: string): string {
  const at = sessionKey.indexOf(DELEGATE_MARKER);
  return at >= 0 ? sessionKey.slice(0, at) : sessionKey;
}

const FILE_PREFIXES = ["memory:", "learned:", "journal:"];

/** The memory and journal folders discovery walks, and the memory index file, as the config sets them (file-memory.ts). */
function fileStoreDirs(config: MindStoneConfig | undefined, paths: MindStoneRuntimePaths): { memoryDir: string; journalDir: string; indexPath: string } {
  // A User agent's store has no path overrides (#391): its files are under its own folder.
  const files = isUserAgentStore(paths) ? {} : (config?.memory?.files ?? {});
  const at = (fallback: string, value: string | undefined) => resolve(value ? (isAbsolute(value) ? value : resolve(paths.dataDir, value)) : fallback);
  return {
    memoryDir: resolve(fileMemoryDirectory({ config, paths }).dir),
    journalDir: at(paths.journalDir, files.journalsDir),
    indexPath: at(paths.memoryIndexPath, files.indexPath),
  };
}

/** The id with a trailing `#<n>` chunk ordinal taken off, when it has one. */
export function memoryIdOfChunk(id: string): string {
  return id.replace(/#\d+$/, "");
}

/**
 * The memories these ids (memory or chunk ids) name, that can be weighted: memory files (front matter), learned
 * memories (front matter, owned by their session's person), transcript chunks the owner's recall indexes (sidecar,
 * owned by their session's person) and configured local documents (sidecar, shared). Anything else (LOG.md, MEMORY.md,
 * a knowledge-base source, a non-owner's transcript, an unknown id) is absent from the result.
 */
export function resolveWeightableMemories(ids: readonly string[], options: { config?: MindStoneConfig; paths?: MindStoneRuntimePaths; documents?: MemoryDocument[] } = {}): Map<string, WeightableMemory> {
  const paths = options.paths ?? runtimePathsFromEnv();
  const out = new Map<string, WeightableMemory>();
  let files: Map<string, MemoryDocument> | undefined;
  const fileDocs = () => (files ??= new Map((options.documents ?? discoverFileMemoryDocuments({ config: options.config, paths })).map((doc) => [doc.id, doc])));
  // A User agent's store never resolves the install's local documents (#531): they are the install's, not the store's.
  const local = new Map((isUserAgentStore(paths) ? [] : (options.config?.memory?.localDocuments ?? [])).map((doc) => [doc.id, doc]));
  const dirs = fileStoreDirs(options.config, paths);
  const real = (path: string) => { try { return realpathSync(path); } catch { return undefined; } };
  const memoryRoot = real(dirs.memoryDir);
  const journalRoot = real(dirs.journalDir);
  const indexReal = real(dirs.indexPath);
  const inside = (path: string, root: string | undefined) => root !== undefined && path.startsWith(root + sep);
  for (const raw of ids) {
    if (typeof raw !== "string" || !raw || out.has(raw)) continue;
    for (const id of raw === memoryIdOfChunk(raw) ? [raw] : [raw, memoryIdOfChunk(raw)]) {
      const found = resolveOne(id);
      if (found) { out.set(raw, found); break; }
    }
  }
  return out;

  function resolveOne(id: string): WeightableMemory | undefined {
    if (FILE_PREFIXES.some((prefix) => id.startsWith(prefix))) {
      const doc = fileDocs().get(id);
      if (!doc?.path) return undefined;
      const path = resolve(doc.path);
      // A symlinked file is never weighted: a write would replace the link with a copy, or reach outside the store.
      try { if (!lstatSync(path).isFile()) return undefined; } catch { return undefined; }
      // A hard-linked file neither: the atomic rename would split the link, leaving the other name with the old text.
      try { if (lstatSync(path).nlink > 1) return undefined; } catch { return undefined; }
      // Only a file in the memory or journal folder, judged on the real path (a symlinked folder can point
      // anywhere), never the memory index (MEMORY.md) and never LOG.md.
      const realPath = real(path);
      if (!realPath || (!inside(realPath, memoryRoot) && !inside(realPath, journalRoot))) return undefined;
      if (realPath === indexReal) return undefined;
      if (id.startsWith("learned:")) {
        let sessionKey: string | undefined;
        try { sessionKey = parseMarkdown(readFileSync(path, "utf-8")).frontmatter.session_key; } catch { return undefined; }
        return { memoryId: id, class: "chat", ownerKey: learnedMemoryOwnerKey(sessionKey), store: "frontmatter", path };
      }
      return { memoryId: id, class: "shared", store: "frontmatter", path };
    }
    if (id.startsWith("transcript:")) {
      const source = lookupSqliteMemorySource(id, paths);
      if (!source || source.kind !== "transcript" || source.metadata.audience === "non_owner") return undefined;
      const sessionKey = typeof source.metadata.sessionKey === "string" ? source.metadata.sessionKey : undefined;
      return { memoryId: id, class: "chat", ownerKey: memoryOwnerKeyOfSession(sessionKey), store: "sidecar" };
    }
    if (local.has(id) && local.get(id)!.kind !== "kb") return { memoryId: id, class: "shared", store: "sidecar" };
    return undefined;
  }
}

// --- The sidecar -------------------------------------------------------------------------------------------------

/** A memory's latest auto-recall (#188 follow-up): when, its final SCRI rank, its raw similarity and its final score. */
export type LastRecalled = { at: string; rank: number; similarity: number; score: number };
type SidecarEntry = { fields?: ExperientialFields; caps?: Record<string, true>; lastRecalled?: LastRecalled };
type SidecarState = { version: 1; memories: Record<string, SidecarEntry> };

export class ExperientialStoreError extends Error {}

function readSidecar(paths: MindStoneRuntimePaths, strict: boolean): SidecarState {
  const file = experientialStatePath(paths);
  if (!existsSync(file)) return { version: 1, memories: {} };
  try {
    const parsed = JSON.parse(readFileSync(file, "utf-8")) as SidecarState;
    if (!parsed || typeof parsed !== "object" || typeof parsed.memories !== "object" || parsed.memories === null) throw new Error("not a weights state");
    // A null-prototype map, so an id such as `__proto__` or `constructor` is only ever a key, never Object's own.
    return { ...parsed, memories: Object.assign(Object.create(null) as Record<string, SidecarEntry>, parsed.memories) };
  } catch (error) {
    // Reads for ranking fail open (no weights); writes refuse rather than overwrite a file that can't be read.
    if (strict) throw new ExperientialStoreError(`the memory weights state can't be read: ${error instanceof Error ? error.message : String(error)}`);
    return { version: 1, memories: {} };
  }
}

function writeAtomic(file: string, content: string, mode: number): void {
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, content, { mode });
  try { chmodSync(temp, mode); } catch { /* best effort */ }
  renameSync(temp, file);
}

/**
 * Writes the sidecar after compacting it: every memory's cap keys older than CAP_KEEP_DAYS are dropped, and a memory
 * left with no fields and no cap keys is dropped whole. A memory whose fields live here (a transcript chunk, a local
 * document) keeps its entry, even after the memory itself is gone: the sidecar does not look memories up.
 */
function writeSidecar(paths: MindStoneRuntimePaths, state: SidecarState, now: Date = new Date()): void {
  for (const [id, entry] of Object.entries(state.memories)) {
    pruneCaps(entry, now);
    if (entry.caps && Object.keys(entry.caps).length === 0) delete entry.caps;
    // A last recall older than LAST_RECALLED_KEEP_DAYS is dropped, so a memory that is gone doesn't keep an entry forever.
    if (entry.lastRecalled && !(Date.parse(entry.lastRecalled.at) >= now.getTime() - LAST_RECALLED_KEEP_DAYS * 86_400_000)) delete entry.lastRecalled;
    if (!entry.fields && !entry.caps && !entry.lastRecalled) delete state.memories[id];
  }
  writeAtomic(experientialStatePath(paths), `${JSON.stringify(state)}\n`, 0o600);
}

// --- Front matter ------------------------------------------------------------------------------------------------

function fieldText(field: ExperientialField, value: ExperientialFields[ExperientialField]): string {
  return `${field}: ${typeof value === "boolean" || typeof value === "number" ? String(value) : String(value)}`;
}

/** A block value's indicator (`|` or `>`, with any chomping or indentation indicator, and an optional comment). */
const BLOCK_SCALAR = /^[|>][-+0-9]*\s*(#.*)?$/;

/**
 * The file with only these keys' top-level front-matter lines changed (a value of `null` removes the line), added at
 * the end of the front matter when missing, or a front matter made when the file has none. The front matter is found
 * exactly as parseMarkdown finds it (a leading BOM kept in place): an opening `---` line, then the first line break
 * followed by `---`. The line ending of added lines is the opening line's, never the body's; every other line keeps
 * its own. Everything from the closing delimiter on (the body) is byte-identical. Throws ExperientialStoreError on a
 * file that opens a front matter it never closes, and on a key held as a block value (left for the owner to edit).
 */
export function rewriteFrontmatterFields(raw: string, changes: Partial<Record<ExperientialField, string | number | boolean | null>>): string {
  const keys = Object.keys(changes) as ExperientialField[];
  const bom = raw.startsWith("\uFEFF") ? "\uFEFF" : "";
  const text = raw.slice(bom.length);
  const opening = /^---(\r?\n)/.exec(text);
  if (!opening) {
    // No front matter (as parseMarkdown reads it): one is made, with the line ending of the body's first line.
    const lines = keys.filter((key) => changes[key] !== null).map((key) => fieldText(key, changes[key] as never));
    if (lines.length === 0) return raw;
    const eol = /^[^\n]*\r\n/.test(text) ? "\r\n" : "\n";
    return `${bom}---${eol}${lines.join(eol)}${eol}---${eol}${eol}${text}`;
  }
  const eol = opening[1]!;
  const openLen = opening[0].length;
  // parseMarkdown: the first "\n---" at or after the first character past the opening line.
  const closeNl = text.indexOf("\n---", openLen);
  if (closeNl === -1) throw new ExperientialStoreError("the file opens a front matter it never closes; edit it by hand");
  const headEnd = closeNl > openLen && text[closeNl - 1] === "\r" ? closeNl - 1 : closeNl;
  const head = text.slice(openLen, headEnd);
  const rest = text.slice(headEnd);
  // Each line with whether it ended in a CR (the last one's is in `rest`).
  const lines = head.length || closeNl > openLen ? head.split("\n").map((line) => (line.endsWith("\r") ? { text: line.slice(0, -1), cr: true } : { text: line, cr: false })) : [];
  if (lines.length > 0) lines[lines.length - 1]!.cr = rest.startsWith("\r");
  const done = new Set<string>();
  const out: Array<{ text: string; cr: boolean }> = [];
  for (const line of lines) {
    const match = /^([A-Za-z0-9_-]+):\s*(.*)$/.exec(line.text);
    if (match && keys.includes(match[1] as ExperientialField)) {
      const key = match[1] as ExperientialField;
      if (BLOCK_SCALAR.test(match[2]!.trim())) throw new ExperientialStoreError(`the front matter holds ${key} as a block; edit it by hand`);
      if (done.has(key)) continue; // a repeated top-level key: the first is rewritten, the rest dropped
      done.add(key);
      if (changes[key] !== null) out.push({ text: fieldText(key, changes[key] as never), cr: line.cr });
      continue;
    }
    out.push(line);
  }
  for (const key of keys) if (!done.has(key) && changes[key] !== null) out.push({ text: fieldText(key, changes[key] as never), cr: eol === "\r\n" });
  // The last line's ending is the one before the closing delimiter, in `rest`.
  const joined = out.map((line, i) => (i < out.length - 1 ? `${line.text}${line.cr ? "\r" : ""}\n` : line.text)).join("");
  if (joined === head) return raw;
  return `${bom}${text.slice(0, openLen)}${joined}${rest}`;
}

/**
 * The rewrite as parseMarkdown reads it: the body unchanged, every other front-matter key unchanged, and each changed
 * key at its new value (or gone). Anything else is refused before the file is written.
 */
function assertOnlyFieldsChanged(raw: string, next: string, changes: Partial<Record<ExperientialField, string | number | boolean | null>>): void {
  const a = parseMarkdown(raw);
  const b = parseMarkdown(next);
  const fail = (what: string) => { throw new ExperientialStoreError(`the front matter couldn't be rewritten safely (${what}); edit it by hand`); };
  if (a.body !== b.body) fail("the body would change");
  for (const key of new Set([...Object.keys(a.frontmatter), ...Object.keys(b.frontmatter)])) {
    if (!(key in changes) && a.frontmatter[key] !== b.frontmatter[key]) fail(`${key} would change`);
  }
  // A removed key may still read from a line nested under another key, which top level no longer hides: not checked.
  for (const [key, want] of Object.entries(changes)) {
    if (want !== null && want !== undefined && b.frontmatter[key] !== String(want)) fail(`${key} would not read back`);
  }
}

const numberOf = (value: unknown): number | undefined => {
  const n = typeof value === "number" ? value : typeof value === "string" && value.trim() ? Number(value.trim()) : NaN;
  return Number.isFinite(n) ? n : undefined;
};
const boolOf = (value: unknown): boolean | undefined => (value === true || value === "true" ? true : value === false || value === "false" ? false : undefined);

function fieldsFromFrontmatter(frontmatter: Record<string, string>): ExperientialFields & { created?: string } {
  const out: ExperientialFields & { created?: string } = {};
  const hits = numberOf(frontmatter.hits); if (hits !== undefined) out.hits = hits;
  const prevented = numberOf(frontmatter.prevented); if (prevented !== undefined) out.prevented = prevented;
  if (frontmatter.last_applied && frontmatter.last_applied !== "null") out.last_applied = frontmatter.last_applied;
  const critical = boolOf(frontmatter.critical); if (critical !== undefined) out.critical = critical;
  const evergreen = boolOf(frontmatter.evergreen); if (evergreen !== undefined) out.evergreen = evergreen;
  const half = numberOf(frontmatter.half_life_days); if (half !== undefined) out.half_life_days = half;
  if (frontmatter.created) out.created = frontmatter.created;
  return out;
}

function readFileFields(path: string): ExperientialFields & { created?: string } {
  return fieldsFromFrontmatter(parseMarkdown(readFileSync(path, "utf-8")).frontmatter);
}

// --- Reading for the ranker --------------------------------------------------------------------------------------

/**
 * Auto-recall's hits with the six fields read live from where each memory keeps them (a memory file's front matter,
 * else the sidecar), so a change is ranked on the next turn whatever the search index last stored. A knowledge-base
 * hit, LOG.md and MEMORY.md are left as they are. Fails open: anything unreadable leaves that hit unchanged.
 * Manual search never calls this (it stays raw-ranked).
 */
export function overlayExperientialFields<T extends MemoryHit>(hits: T[], options: { paths?: MindStoneRuntimePaths } = {}): T[] {
  if (hits.length === 0) return hits;
  const paths = options.paths ?? runtimePathsFromEnv();
  let sidecar: SidecarState | undefined;
  const fileCache = new Map<string, (ExperientialFields & { created?: string }) | undefined>();
  return hits.map((hit) => {
    try {
      if (hit.kind === "kb") return hit;
      const id = hit.sourceId || memoryIdOfChunk(hit.id);
      let fields: (ExperientialFields & { created?: string }) | undefined;
      if (FILE_PREFIXES.some((prefix) => id.startsWith(prefix)) && hit.path) {
        // The path discovery or the index gave the hit: its own file, read for its front matter only.
        const path = resolve(hit.path);
        if (!fileCache.has(path)) fileCache.set(path, existsSync(path) ? readFileFields(path) : undefined);
        fields = fileCache.get(path);
      } else {
        sidecar ??= readSidecar(paths, false);
        fields = sidecar.memories[id]?.fields;
      }
      if (!fields) return hit;
      const metadata: Record<string, unknown> = { ...(hit.metadata ?? {}) };
      for (const field of [...EXPERIENTIAL_FIELDS, "created"] as const) {
        const value = (fields as Record<string, unknown>)[field];
        if (value !== undefined) metadata[field] = value;
      }
      return { ...hit, metadata };
    } catch {
      return hit;
    }
  });
}

/** The six fields of one weightable memory, as the ranker would read them now. */
export function readExperientialFields(memory: WeightableMemory, options: { paths?: MindStoneRuntimePaths } = {}): ExperientialFields {
  const paths = options.paths ?? runtimePathsFromEnv();
  if (memory.store === "frontmatter" && memory.path) {
    const { created: _created, ...fields } = readFileFields(memory.path);
    return fields;
  }
  return { ...(readSidecar(paths, false).memories[memory.memoryId]?.fields ?? {}) };
}

// --- Writing -----------------------------------------------------------------------------------------------------

export type FieldChangeRecord = { delta?: number; value?: string | number | boolean | null; total?: number };

export type WeightLogEntry = {
  ts: string;
  memoryId: string;
  chunkId?: string;
  source: WeightSource;
  turnId?: string;
  changes: Partial<Record<ExperientialField, FieldChangeRecord>>;
  reason?: WeightReason;
  answers?: Record<string, { value: boolean; probability: number; certain: boolean }>;
  definitionHash?: string;
};

function appendLog(paths: MindStoneRuntimePaths, entry: WeightLogEntry): void {
  const file = experientialLogPath(paths);
  mkdirSync(dirname(file), { recursive: true });
  appendFileSync(file, `${JSON.stringify(entry)}\n`, { mode: 0o600 });
}

type FieldPatch = { hitsDelta?: number; preventedDelta?: number; lastApplied?: string | null; critical?: boolean; evergreen?: boolean; halfLifeDays?: number | null };

/**
 * Applies one patch to the memory's own store and logs every field that changed. Returns the fields after, and the
 * file written (the caller re-indexes it), when one was. With `state`, the sidecar part is written into that state
 * (the caller writes it once).
 */
function applyPatch(memory: WeightableMemory, patch: FieldPatch, ctx: { paths: MindStoneRuntimePaths; state: SidecarState; source: WeightSource; now: Date; turnId?: string; chunkId?: string; reason?: WeightReason; answers?: WeightLogEntry["answers"]; definitionHash?: string }): { fields: ExperientialFields; file?: string } {
  const before = memory.store === "frontmatter" && memory.path ? (({ created: _c, ...f }) => f)(readFileFields(memory.path)) : { ...(ctx.state.memories[memory.memoryId]?.fields ?? {}) };
  const after: ExperientialFields = { ...before };
  const changes: WeightLogEntry["changes"] = {};
  if (patch.hitsDelta) {
    after.hits = Math.max(0, (before.hits ?? 0) + patch.hitsDelta);
    if (after.hits !== (before.hits ?? 0)) changes.hits = { delta: after.hits - (before.hits ?? 0), total: after.hits };
  }
  if (patch.preventedDelta) {
    after.prevented = Math.max(0, (before.prevented ?? 0) + patch.preventedDelta);
    if (after.prevented !== (before.prevented ?? 0)) changes.prevented = { delta: after.prevented - (before.prevented ?? 0), total: after.prevented };
  }
  if (patch.lastApplied !== undefined && patch.lastApplied !== (before.last_applied ?? null)) {
    if (patch.lastApplied === null) delete after.last_applied; else after.last_applied = patch.lastApplied;
    changes.last_applied = { value: patch.lastApplied };
  }
  if (patch.critical !== undefined && patch.critical !== (before.critical ?? false)) { after.critical = patch.critical; changes.critical = { value: patch.critical }; }
  if (patch.evergreen !== undefined && patch.evergreen !== (before.evergreen ?? false)) { after.evergreen = patch.evergreen; changes.evergreen = { value: patch.evergreen }; }
  if (patch.halfLifeDays !== undefined && patch.halfLifeDays !== (before.half_life_days ?? null)) {
    if (patch.halfLifeDays === null) delete after.half_life_days; else after.half_life_days = patch.halfLifeDays;
    changes.half_life_days = { value: patch.halfLifeDays };
  }
  const changed = Object.keys(changes) as ExperientialField[];
  if (changed.length === 0) return { fields: before };
  let file: string | undefined;
  if (memory.store === "frontmatter" && memory.path) {
    // Never through a link: a symlink would be replaced by a copy (the resolver already refuses one).
    const linkStat = lstatSync(memory.path);
    if (linkStat.isSymbolicLink()) throw new ExperientialStoreError("the memory file is a symbolic link; it is not weighted");
    if (linkStat.nlink > 1) throw new ExperientialStoreError("the memory file has other hard links; it is not weighted");
    const raw = readFileSync(memory.path, "utf-8");
    const fm: Partial<Record<ExperientialField, string | number | boolean | null>> = {};
    for (const field of changed) fm[field] = (after as Record<string, unknown>)[field] === undefined ? null : (after as Record<string, string | number | boolean>)[field]!;
    const next = rewriteFrontmatterFields(raw, fm);
    assertOnlyFieldsChanged(raw, next, fm);
    const mode = statSync(memory.path).mode & 0o777;
    writeAtomic(memory.path, next, mode || 0o600);
    file = memory.path;
  } else {
    const entry = (ctx.state.memories[memory.memoryId] ??= {});
    entry.fields = after;
  }
  appendLog(ctx.paths, {
    ts: ctx.now.toISOString(),
    memoryId: memory.memoryId,
    ...(ctx.chunkId && ctx.chunkId !== memory.memoryId ? { chunkId: ctx.chunkId } : {}),
    source: ctx.source,
    ...(ctx.turnId ? { turnId: ctx.turnId } : {}),
    changes,
    ...(ctx.reason ? { reason: ctx.reason } : {}),
    ...(ctx.answers ? { answers: ctx.answers } : {}),
    ...(ctx.definitionHash ? { definitionHash: ctx.definitionHash } : {}),
  });
  return { fields: after, ...(file ? { file } : {}) };
}

const shortHash = (value: string) => createHash("sha256").update(value).digest("hex").slice(0, 16);
const utcDay = (now: Date) => now.toISOString().slice(0, 10);

/** The use-cap key: one bump per memory per conversation per UTC day. */
export function useCapKey(conversationKey: string, now: Date): string {
  return `${shortHash(conversationKey)}|${utcDay(now)}`;
}

function pruneCaps(entry: SidecarEntry, now: Date): void {
  if (!entry.caps) return;
  const oldest = utcDay(new Date(now.getTime() - CAP_KEEP_DAYS * 86_400_000));
  for (const key of Object.keys(entry.caps)) if ((key.split("|").at(-1) ?? "") < oldest) delete entry.caps[key];
}

/** Whether this memory already had its one use bump today in this conversation (read only). */
export function useCapReached(memoryId: string, conversationKey: string, options: { paths?: MindStoneRuntimePaths; now?: Date } = {}): boolean {
  const paths = options.paths ?? runtimePathsFromEnv();
  return Boolean(readSidecar(paths, false).memories[memoryId]?.caps?.[useCapKey(conversationKey, options.now ?? new Date())]);
}

export type UseResult = { applied: boolean; capped: boolean; fields: ExperientialFields; file?: string };

/**
 * An automatic use (a memory read by the agent, or the decision model's both-yes): `hits` +1 and `last_applied` = now,
 * unless this memory already had its bump today in this conversation (then nothing changes, `capped`).
 */
export function recordAutomaticUse(input: {
  memory: WeightableMemory;
  reason: AutoUseReason;
  conversationKey: string;
  turnId?: string;
  chunkId?: string;
  answers?: WeightLogEntry["answers"];
  definitionHash?: string;
  paths?: MindStoneRuntimePaths;
  now?: Date;
}): UseResult {
  const paths = input.paths ?? runtimePathsFromEnv();
  const now = input.now ?? new Date();
  const state = readSidecar(paths, true);
  const entry = (state.memories[input.memory.memoryId] ??= {});
  pruneCaps(entry, now);
  const cap = useCapKey(input.conversationKey, now);
  if (entry.caps?.[cap]) return { applied: false, capped: true, fields: readExperientialFields(input.memory, { paths }) };
  const result = applyPatch(input.memory, { hitsDelta: 1, lastApplied: now.toISOString() }, { paths, state, source: "auto", now, reason: input.reason, ...(input.turnId ? { turnId: input.turnId } : {}), ...(input.chunkId ? { chunkId: input.chunkId } : {}), ...(input.answers ? { answers: input.answers } : {}), ...(input.definitionHash ? { definitionHash: input.definitionHash } : {}) });
  (entry.caps ??= {})[cap] = true;
  writeSidecar(paths, state, now);
  return { applied: true, capped: false, ...result };
}

export type AgentFeedbackResult = { applied: boolean; capped: boolean; fields: ExperientialFields; file?: string };

/** The cap key of an agent's "prevented": one per memory per conversation per UTC day, apart from the use cap. */
export function preventedCapKey(conversationKey: string, now: Date): string {
  return `prevented|${useCapKey(conversationKey, now)}`;
}

/**
 * The agent's own `memory_feedback` call (the caller has checked the turn may make it and owns the memory):
 * - helped: a use (`hits` +1, `last_applied` = now), under the shared use cap (memory read, decision both-yes and
 *   helped share one bump per memory per conversation per UTC day);
 * - prevented: `prevented` +1 and `last_applied` = now, at most once per memory per conversation per UTC day (its own
 *   cap, so a read earlier in the conversation doesn't use up the stronger signal).
 * A capped call changes nothing.
 */
export function recordAgentFeedback(input: {
  memory: WeightableMemory;
  outcome: "helped" | "prevented";
  conversationKey: string;
  turnId?: string;
  chunkId?: string;
  paths?: MindStoneRuntimePaths;
  now?: Date;
}): AgentFeedbackResult {
  const paths = input.paths ?? runtimePathsFromEnv();
  const now = input.now ?? new Date();
  const state = readSidecar(paths, true);
  const entry = (state.memories[input.memory.memoryId] ??= {});
  pruneCaps(entry, now);
  const cap = input.outcome === "helped" ? useCapKey(input.conversationKey, now) : preventedCapKey(input.conversationKey, now);
  if (entry.caps?.[cap]) return { applied: false, capped: true, fields: readExperientialFields(input.memory, { paths }) };
  const patch: FieldPatch = input.outcome === "helped" ? { hitsDelta: 1, lastApplied: now.toISOString() } : { preventedDelta: 1, lastApplied: now.toISOString() };
  const result = applyPatch(input.memory, patch, { paths, state, source: "agent", now, ...(input.turnId ? { turnId: input.turnId } : {}), ...(input.chunkId ? { chunkId: input.chunkId } : {}) });
  (entry.caps ??= {})[cap] = true;
  writeSidecar(paths, state, now);
  return { applied: true, capped: false, ...result };
}

/**
 * The transcript event recording which memories the agent's `mindstone_memory_search` showed or `mindstone_memory_read`
 * opened in a conversation (#188): ids only, left out of the recall index. With the recall events, it is what the person
 * may mark in that conversation.
 */
export const MEMORY_TOOL_FOUND_EVENT = "memory_tool_found";

/** The cap key of the owner's own helped (#188): one per memory per conversation per UTC day, apart from every other cap. */
export function ownerHelpedCapKey(conversationKey: string, now: Date): string {
  return `owner-helped|${useCapKey(conversationKey, now)}`;
}

/** The cap key of the owner's own prevented (#188): one per memory per conversation per UTC day, apart from every other cap. */
export function ownerPreventedCapKey(conversationKey: string, now: Date): string {
  return `owner-prevented|${useCapKey(conversationKey, now)}`;
}

export type OwnerFeedbackResult = { applied: boolean; capped: boolean; fields: ExperientialFields; file?: string };

/**
 * A person's own "This helped" or "This prevented a mistake" on a memory (#188), from the owner's route (the caller has
 * checked the request is the memory's owner's and the memory came up in that conversation). No tool reaches it.
 * - helped: `hits` +1 and `last_applied` = now, logged `source: "owner"`, `reason: "owner_helped"`;
 * - prevented: `prevented` +1 and `last_applied` = now, logged `source: "owner"`, `reason: "owner_prevented"`.
 * Each has the owner's own cap, one per memory per conversation per UTC day, independent of the read, agent and use
 * check caps, so an earlier read in the conversation doesn't use up the person's click. A capped call changes nothing.
 */
export function recordOwnerFeedback(input: {
  memory: WeightableMemory;
  outcome: "helped" | "prevented";
  conversationKey: string;
  chunkId?: string;
  paths?: MindStoneRuntimePaths;
  now?: Date;
}): OwnerFeedbackResult {
  const paths = input.paths ?? runtimePathsFromEnv();
  const now = input.now ?? new Date();
  const state = readSidecar(paths, true);
  const entry = (state.memories[input.memory.memoryId] ??= {});
  pruneCaps(entry, now);
  const ownerCap = input.outcome === "helped" ? ownerHelpedCapKey(input.conversationKey, now) : ownerPreventedCapKey(input.conversationKey, now);
  if (entry.caps?.[ownerCap]) return { applied: false, capped: true, fields: readExperientialFields(input.memory, { paths }) };
  const patch: FieldPatch = input.outcome === "helped" ? { hitsDelta: 1, lastApplied: now.toISOString() } : { preventedDelta: 1, lastApplied: now.toISOString() };
  const reason: OwnerFeedbackReason = input.outcome === "helped" ? "owner_helped" : "owner_prevented";
  const result = applyPatch(input.memory, patch, { paths, state, source: "owner", now, reason, ...(input.chunkId ? { chunkId: input.chunkId } : {}) });
  (entry.caps ??= {})[ownerCap] = true;
  writeSidecar(paths, state, now);
  return { applied: true, capped: false, ...result };
}

/** The owner's settings on one memory (the caller has checked they own it): critical, evergreen, half_life_days (null clears it). */
export function setMemoryWeightSettings(input: {
  memory: WeightableMemory;
  critical?: boolean;
  evergreen?: boolean;
  halfLifeDays?: number | null;
  paths?: MindStoneRuntimePaths;
  now?: Date;
}): { fields: ExperientialFields; file?: string } {
  const paths = input.paths ?? runtimePathsFromEnv();
  const now = input.now ?? new Date();
  const state = readSidecar(paths, true);
  const result = applyPatch(input.memory, {
    ...(input.critical !== undefined ? { critical: input.critical } : {}),
    ...(input.evergreen !== undefined ? { evergreen: input.evergreen } : {}),
    ...(input.halfLifeDays !== undefined ? { halfLifeDays: input.halfLifeDays } : {}),
  }, { paths, state, source: "owner", now });
  if (input.memory.store === "sidecar") writeSidecar(paths, state, now);
  return result;
}

/** A valid half_life_days from the owner: a whole number of days in range, or null (clear). */
export function isHalfLifeDays(value: unknown): value is number | null {
  return value === null || (typeof value === "number" && Number.isInteger(value) && value >= HALF_LIFE_DAYS_MIN && value <= HALF_LIFE_DAYS_MAX);
}

/** The most recent weight-log entries of these memories, newest first (at most `limit` each): ids, sources, deltas or values, times. Never text. */
export function recentWeightChanges(memoryIds: readonly string[], options: { limit?: number; paths?: MindStoneRuntimePaths } = {}): Map<string, WeightLogEntry[]> {
  const paths = options.paths ?? runtimePathsFromEnv();
  const limit = Math.max(1, Math.min(100, options.limit ?? 10));
  const wanted = new Set(memoryIds);
  const out = new Map<string, WeightLogEntry[]>();
  const file = experientialLogPath(paths);
  if (wanted.size === 0 || !existsSync(file)) return out;
  let lines: string[];
  try { lines = readFileSync(file, "utf-8").split("\n"); } catch { return out; }
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    const line = lines[i]!.trim();
    if (!line) continue;
    let entry: WeightLogEntry;
    try { entry = JSON.parse(line) as WeightLogEntry; } catch { continue; }
    if (!wanted.has(entry.memoryId)) continue;
    const list = out.get(entry.memoryId) ?? [];
    if (list.length >= limit) continue;
    list.push(entry);
    out.set(entry.memoryId, list);
  }
  return out;
}

/** Why the weights sidecar can't be read, or undefined when it can (or doesn't exist yet): every write is refused until then. */
export function experientialStateProblem(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string | undefined {
  try {
    readSidecar(paths, true);
    return undefined;
  } catch (error) {
    return error instanceof Error ? error.message : String(error);
  }
}

/** A memory's last recall is kept this many days after it happened (an entry per memory recalled since). */
export const LAST_RECALLED_KEEP_DAYS = 30;

const finiteRounded = (value: unknown, places: number): number | undefined =>
  typeof value === "number" && Number.isFinite(value) ? Math.round(value * 10 ** places) / 10 ** places : undefined;

/** Ids never used as a sidecar key on a write or a read: they name Object's own properties. */
const UNSAFE_IDS: ReadonlySet<string> = new Set(["__proto__", "constructor", "prototype"]);

/** A recorded last recall, or undefined when any field has the wrong type (an edited or damaged sidecar). */
function validLastRecalled(value: unknown): LastRecalled | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { at, rank, similarity, score } = value as Record<string, unknown>;
  if (typeof at !== "string" || !Number.isFinite(Date.parse(at))) return undefined;
  if (typeof rank !== "number" || !Number.isInteger(rank) || rank < 1) return undefined;
  if (typeof similarity !== "number" || !(similarity >= 0 && similarity <= 1)) return undefined;
  if (typeof score !== "number" || !Number.isFinite(score)) return undefined;
  return { at, rank, similarity, score };
}

/**
 * Records, for each memory auto-recall just injected, its latest recall: the time, its final SCRI rank among the turn's
 * candidates, its raw similarity and its final score (numbers only, never text). Only a memory the turn's trusted
 * caller may weight is recorded (mayWeighMemory: a shared memory, or a chat-derived memory of their own
 * conversations), so it is always the owner's own recall. A memory recalled as several chunks is recorded once, with
 * its best rank. Knowledge-base hits are not recorded. One sidecar write for the whole turn; each memory keeps only
 * its latest recall, which replaces the one before. Called only for auto-recall, never for the agent's manual search.
 * Throws on a sidecar it can't read, and never overwrites it (the caller swallows the error).
 */
export function recordLastRecalled(
  hits: ReadonlyArray<{ memoryId: string; kind?: string; rank?: unknown; similarity?: unknown; score?: unknown }>,
  options: { callerKey: string; config?: MindStoneConfig; paths?: MindStoneRuntimePaths; now?: Date },
): number {
  const usable = hits.flatMap((hit) => {
    if (typeof hit.memoryId !== "string" || !hit.memoryId || hit.kind === "kb") return [];
    const rank = finiteRounded(hit.rank, 0);
    const similarity = finiteRounded(hit.similarity, 4);
    const score = finiteRounded(hit.score, 4);
    return rank !== undefined && rank >= 1 && similarity !== undefined && similarity >= 0 && similarity <= 1 && score !== undefined ? [{ memoryId: hit.memoryId, rank, similarity, score }] : [];
  });
  if (usable.length === 0) return 0;
  const paths = options.paths ?? runtimePathsFromEnv();
  const memories = resolveWeightableMemories(usable.map((hit) => hit.memoryId), { config: options.config, paths });
  const best = new Map<string, (typeof usable)[number]>();
  for (const hit of usable) {
    const memory = memories.get(hit.memoryId);
    if (!memory || !mayWeighMemory(memory, options.callerKey) || UNSAFE_IDS.has(memory.memoryId)) continue;
    const before = best.get(memory.memoryId);
    if (before && before.rank <= hit.rank) continue;
    best.set(memory.memoryId, hit);
  }
  if (best.size === 0) return 0;
  const now = options.now ?? new Date();
  const state = readSidecar(paths, true);
  for (const [memoryId, hit] of best) {
    const entry = (state.memories[memoryId] ??= {});
    entry.lastRecalled = { at: now.toISOString(), rank: hit.rank, similarity: hit.similarity, score: hit.score };
  }
  writeSidecar(paths, state, now);
  return best.size;
}

/** The memories' latest recalls, as recorded (read only; an unreadable sidecar, or an entry of the wrong types, reads as none). */
export function readLastRecalled(memoryIds: readonly string[], options: { paths?: MindStoneRuntimePaths } = {}): Map<string, LastRecalled> {
  const state = readSidecar(options.paths ?? runtimePathsFromEnv(), false);
  const out = new Map<string, LastRecalled>();
  for (const id of memoryIds) {
    if (typeof id !== "string" || UNSAFE_IDS.has(id) || !Object.hasOwn(state.memories, id)) continue;
    const last = validLastRecalled(state.memories[id]?.lastRecalled);
    if (last) out.set(id, last);
  }
  return out;
}
