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
import { appendFileSync, chmodSync, existsSync, mkdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { createHash, randomBytes } from "node:crypto";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";
import type { MindStoneConfig } from "../config/index.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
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

/** owner: the memory's owner (settings); agent: the agent's memory_feedback tool; auto: a memory read or the decision model. */
export type WeightSource = "owner" | "agent" | "auto";
/** Why an automatic change was made. */
export type AutoUseReason = "memory_read" | "decision_used_and_depended";

export function experientialStatePath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(paths.dataDir, "memory-weights", "state.json");
}

export function experientialLogPath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(paths.dataDir, "logs", "memory-weights.jsonl");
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
 * Console user who is not an admin, the install owner otherwise. Undefined with no session key (owner unknown: no one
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

/** Whether `ownerKey` may weight this memory: a shared memory by anyone allowed to edit memory files, a chat one only by its owner. */
export function mayWeighMemory(memory: WeightableMemory, ownerKey: string | undefined): boolean {
  if (memory.class === "shared") return true;
  return ownerKey !== undefined && memory.ownerKey !== undefined && memory.ownerKey === ownerKey;
}

const FILE_PREFIXES = ["memory:", "learned:", "journal:"];

/** The memory and journal folders discovery walks, and the memory index file, as the config sets them (file-memory.ts). */
function fileStoreDirs(config: MindStoneConfig | undefined, paths: MindStoneRuntimePaths): { memoryDir: string; journalDir: string; indexPath: string } {
  const files = config?.memory?.files ?? {};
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
  const local = new Map((options.config?.memory?.localDocuments ?? []).map((doc) => [doc.id, doc]));
  const dirs = fileStoreDirs(options.config, paths);
  const memoryDir = dirs.memoryDir + sep;
  const journalDir = dirs.journalDir + sep;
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
      // Only a file in the memory or journal folder, never the memory index (MEMORY.md) and never LOG.md.
      if (!path.startsWith(memoryDir) && !path.startsWith(journalDir)) return undefined;
      if (path === dirs.indexPath) return undefined;
      if (id.startsWith("learned:")) {
        let sessionKey: string | undefined;
        try { sessionKey = parseMarkdown(readFileSync(path, "utf-8")).frontmatter.session_key; } catch { return undefined; }
        return { memoryId: id, class: "chat", ownerKey: memoryOwnerKeyOfSession(sessionKey), store: "frontmatter", path };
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

type SidecarEntry = { fields?: ExperientialFields; caps?: Record<string, true> };
type SidecarState = { version: 1; memories: Record<string, SidecarEntry> };

export class ExperientialStoreError extends Error {}

function readSidecar(paths: MindStoneRuntimePaths, strict: boolean): SidecarState {
  const file = experientialStatePath(paths);
  if (!existsSync(file)) return { version: 1, memories: {} };
  try {
    const parsed = JSON.parse(readFileSync(file, "utf-8")) as SidecarState;
    if (!parsed || typeof parsed !== "object" || typeof parsed.memories !== "object" || parsed.memories === null) throw new Error("not a weights state");
    return parsed;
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

function writeSidecar(paths: MindStoneRuntimePaths, state: SidecarState): void {
  writeAtomic(experientialStatePath(paths), `${JSON.stringify(state)}\n`, 0o600);
}

// --- Front matter ------------------------------------------------------------------------------------------------

function fieldText(field: ExperientialField, value: ExperientialFields[ExperientialField]): string {
  return `${field}: ${typeof value === "boolean" || typeof value === "number" ? String(value) : String(value)}`;
}

/**
 * The file with only these keys' top-level front-matter lines changed (a value of `null` removes the line), added at
 * the end of the front matter when missing, or a front matter made when the file has none. Everything from the
 * closing `---` on (the body) is byte-identical. Throws on a key held as a block scalar (left for the owner to edit).
 */
export function rewriteFrontmatterFields(raw: string, changes: Partial<Record<ExperientialField, string | number | boolean | null>>): string {
  const keys = Object.keys(changes) as ExperientialField[];
  const eol = raw.includes("\r\n") ? "\r\n" : "\n";
  const openLen = raw.startsWith(`---${eol}`) ? 3 + eol.length : 0;
  const closeAt = openLen ? raw.indexOf(`${eol}---`, openLen - eol.length) : -1;
  if (!openLen || closeAt === -1) {
    const lines = keys.filter((key) => changes[key] !== null).map((key) => fieldText(key, changes[key] as never));
    if (lines.length === 0) return raw;
    return `---${eol}${lines.join(eol)}${eol}---${eol}${eol}${raw}`;
  }
  const head = raw.slice(openLen, closeAt);
  const rest = raw.slice(closeAt);
  const lines = head.length ? head.split(eol) : [];
  const done = new Set<string>();
  const out: string[] = [];
  for (const line of lines) {
    const match = /^([A-Za-z0-9_-]+):\s*(.*)$/.exec(line);
    if (match && keys.includes(match[1] as ExperientialField)) {
      const key = match[1] as ExperientialField;
      const value = match[2]!.trim();
      if (value === ">" || value === ">-" || value === "|" || value === "|-") throw new ExperientialStoreError(`the front matter holds ${key} as a block; edit it by hand`);
      if (done.has(key)) continue; // a repeated top-level key: the first is rewritten, the rest dropped
      done.add(key);
      if (changes[key] !== null) out.push(fieldText(key, changes[key] as never));
      continue;
    }
    out.push(line);
  }
  for (const key of keys) if (!done.has(key) && changes[key] !== null) out.push(fieldText(key, changes[key] as never));
  if (out.join(eol) === head) return raw;
  return `${raw.slice(0, openLen)}${out.join(eol)}${rest}`;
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
  reason?: AutoUseReason;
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
function applyPatch(memory: WeightableMemory, patch: FieldPatch, ctx: { paths: MindStoneRuntimePaths; state: SidecarState; source: WeightSource; now: Date; turnId?: string; chunkId?: string; reason?: AutoUseReason; answers?: WeightLogEntry["answers"]; definitionHash?: string }): { fields: ExperientialFields; file?: string } {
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
    const raw = readFileSync(memory.path, "utf-8");
    const fm: Partial<Record<ExperientialField, string | number | boolean | null>> = {};
    for (const field of changed) fm[field] = (after as Record<string, unknown>)[field] === undefined ? null : (after as Record<string, string | number | boolean>)[field]!;
    const mode = statSync(memory.path).mode & 0o777;
    writeAtomic(memory.path, rewriteFrontmatterFields(raw, fm), mode || 0o600);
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
  writeSidecar(paths, state);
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
  writeSidecar(paths, state);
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
  if (input.memory.store === "sidecar") writeSidecar(paths, state);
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
