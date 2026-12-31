import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync } from "node:fs";
import { basename, dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { DatabaseSync, type SQLInputValue, type StatementSync } from "node:sqlite";
import { estimatePromptTokens } from "../context/index.js";
import type { MindStoneConfig } from "../config/index.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { agentDataDir } from "../paths/agent.js";
import { SCOPE_DIMENSIONS as RECALL_SCOPE_DIMENSIONS, scopeMatchesRecallFilter } from "../app-engine/types.js";
import { connectorOwnerSenders, isOwnerDirectMessage } from "../channels/session.js";
import type { TranscriptEntry } from "../transcript/index.js";
import { stripGatewayNotes } from "../channels/gateway-notes.js";
import { createMemoryEmbeddingProvider, embeddingFailureCause, memoryEmbeddingSpec, type MemoryEmbeddingProvider } from "./embedding.js";
import { discoverFileMemoryDocuments, isLearnedMemoryId } from "./file-memory.js";
import { memoryRecordDateMs, memoryRecordInRange, type MemoryDatable } from "./record-date.js";
import { redactSecrets } from "./redact.js";
import type { MemoryDocument, MemoryHit, MemoryQuery, MemoryRecallProvider, MemorySearchFilter } from "./types.js";
import { withUsagePurpose } from "../usage/attribution.js";

export type SqliteMemoryBackfillOptions = {
  config?: MindStoneConfig;
  paths?: MindStoneRuntimePaths;
  includeFileMemory?: boolean;
  includeTranscripts?: boolean;
};

export type SqliteMemoryEmbeddingBackfillOptions = {
  config?: MindStoneConfig;
  paths?: MindStoneRuntimePaths;
  provider?: MemoryEmbeddingProvider;
  batchSize?: number;
  force?: boolean;
  /** Embed the newest chunks first (live indexing, #106), so a backlog doesn't hold up the latest turn. */
  newestFirst?: boolean;
  /**
   * At most this many chunks another model (or an unrecorded one) embedded
   * are embedded again in this run, newest first; chunks with no vector are
   * always embedded. Absent: all of them (#140 review: a whole-index
   * re-embed on the per-turn queue held up every later turn's own chunks).
   */
  otherModelLimit?: number;
  /** With otherModelLimit: only chunks another model (or an unrecorded one) embedded; chunks with no vector are left (#157). */
  otherModelOnly?: boolean;
  /**
   * Awaited before each request to the embedder: the gateway waits here while turns run (#157).
   * After it, a chunk removed or rewritten meanwhile is left out of the request.
   */
  beforeBatch?: () => Promise<void>;
  /**
   * At most this many chunks sent alone in this run, after which it ends without an error (#170 review 3):
   * the turn's update and the paced re-embed pass MEMORY_EMBED_SINGLES_PER_RUN, since another run follows.
   * Absent: no limit, so `mindstone memory backfill --embed` still does them all in one run.
   */
  singlesPerRun?: number;
  /** How long its writes wait for the lock (default 5 s). */
  busyTimeoutMs?: number;
};

/** How many of another model's chunks each turn's index update embeds again (#140 review). */
export const MEMORY_REEMBED_PER_TURN = 128;

/**
 * Chunks a request when the gateway embeds another model's chunks again (#157):
 * a turn's query that arrives meanwhile waits behind at most this many on an
 * embedder that answers one request at a time.
 */
export const MEMORY_REEMBED_BATCH = 4;

/**
 * After this many refusals on its own, a chunk isn't sent to that model again
 * (#170): it stays found by its words, and the rest of the index goes on being
 * embedded. A chunk whose text changes is tried afresh.
 */
export const MEMORY_EMBED_SKIP_AFTER = 3;

/**
 * A chunk's refusals count at most once per this long (#170 review), so reaching
 * MEMORY_EMBED_SKIP_AFTER takes at least 20 minutes of refusals, not one burst of runs.
 */
export const MEMORY_EMBED_REFUSAL_SPACING_MS = 10 * 60 * 1000;

/**
 * How long a skipped chunk stays skipped after its last counted refusal (#170 review 2):
 * then it is sent again (last), since an embedder that refused on and off, or was
 * fixed under the same model name, may take it now. Its count starts again then
 * (#170 review 3), so it takes MEMORY_EMBED_SKIP_AFTER spaced refusals to skip it again.
 */
export const MEMORY_EMBED_SKIP_RETRY_MS = 24 * 60 * 60 * 1000;

/**
 * How many chunks a turn's update or a paced re-embed sends alone (#170 review 3). A run that
 * reaches it ends there, without an error; what it counted is held back, so the next run gets
 * further. This bounds what a turn's update, or a day's expired skips, can cost. A full
 * backfill (`mindstone memory backfill --embed`) has no such limit.
 */
export const MEMORY_EMBED_SINGLES_PER_RUN = 32;

/**
 * The start of the short text sent after a request none of whose chunks went in, to tell a refused text
 * from a refusing embedder (#170 review). A random word follows it each time, so a cache can't answer it.
 */
export const MEMORY_EMBED_PROBE_TEXT = "memory";

export type SqliteMemoryEmbeddingBackfillResult = {
  databasePath: string;
  providerId: string;
  model: string;
  chunksConsidered: number;
  chunksEmbedded: number;
  /** Chunks the embedder refused on their own in this run (#170); after MEMORY_EMBED_SKIP_AFTER they are skipped for that model. */
  chunksRejected: number;
  dimensions?: number;
};

export type SqliteMemoryBackfillResult = {
  databasePath: string;
  sourcesIndexed: number;
  chunksIndexed: number;
  chunkEmbeddingsPreserved: number;
  fileDocuments: number;
  transcriptDocuments: number;
  /** Transcript sources removed because this pass no longer indexes them (#62). */
  transcriptSourcesPruned: number;
};

export type SqliteVecStatus = {
  available: boolean;
  version?: string;
  extensionPath?: string;
  error?: string;
};

export type SqliteMemoryBloatStats = {
  databaseBytes: number;
  walBytes: number;
  shmBytes: number;
  pageSize: number;
  pageCount: number;
  freelistCount: number;
  estimatedFreeBytes: number;
};

export type SqliteMemoryIndexStats = {
  databasePath: string;
  present: boolean;
  sources: number;
  chunks: number;
  embeddedChunks: number;
  duplicateTextChunks: number;
  vectorBackend: "sqlite-vec" | "js-cosine" | "lexical";
  sqliteVec: SqliteVecStatus;
  updatedAt?: string;
  bloat?: SqliteMemoryBloatStats;
  error?: string;
};

export type SqliteMemoryMaintenanceOptions = {
  paths?: MindStoneRuntimePaths;
  dryRun?: boolean;
  removeStaleSources?: boolean;
  deduplicateText?: boolean;
  optimize?: boolean;
  vacuum?: boolean;
};

export type SqliteMemoryMaintenanceResult = {
  databasePath: string;
  present: boolean;
  dryRun: boolean;
  staleSourcesFound: number;
  staleSourcesRemoved: number;
  duplicateTextChunksFound: number;
  duplicateTextChunksRemoved: number;
  emptySourcesFound: number;
  emptySourcesRemoved: number;
  optimized: boolean;
  vacuumed: boolean;
  before?: Pick<SqliteMemoryIndexStats, "sources" | "chunks" | "embeddedChunks" | "duplicateTextChunks" | "bloat">;
  after?: Pick<SqliteMemoryIndexStats, "sources" | "chunks" | "embeddedChunks" | "duplicateTextChunks" | "bloat">;
  error?: string;
};

type StoredChunk = {
  chunk_id: string;
  source_id: string;
  kind: string;
  path?: string;
  title?: string;
  ordinal: number;
  text: string;
  token_estimate: number;
  embedding_json?: string;
  embedding_spec?: string;
  metadata_json?: string;
  /** The source's stored date: selected only for a memory search tool query (#120). */
  source_timestamp?: string | null;
};

const DEFAULT_CHUNK_CHARS = 2400;

/**
 * The most distinct query words one word search sends to FTS5 (#317 review): each is a term of one
 * compound SELECT, which SQLite caps at 500. Scoring still uses every word of the query.
 */
export const MEMORY_FTS_MAX_WORDS = 400;
const DEFAULT_OVERLAP_CHARS = 240;

export function sqliteMemoryDatabasePath(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(paths.vectorDir, "memory.sqlite");
}

function hashText(text: string): string {
  return createHash("sha256").update(text).digest("hex");
}

function sqliteVecExtensionPath(env: NodeJS.ProcessEnv = process.env): string | undefined {
  return env.MINDSTONE_SQLITE_VEC_EXTENSION?.trim() || env.SQLITE_VEC_EXTENSION?.trim() || undefined;
}

let bundledVecPath: string | null | undefined;
/**
 * The sqlite-vec build from the optional `sqlite-vec` package, when one is installed for this platform
 * (#317). Looked for only where this package's own install puts it: core's node_modules, or the
 * workspace root's (packages/<core>/../../node_modules). Never a parent folder's node_modules or a
 * global one, as require() would search, and none of the package's code is run: the platform build
 * (sqlite-vec-<os>-<arch>/vec0.<ext>) is found the way the package's getLoadablePath names it.
 */
function bundledSqliteVecPath(): string | undefined {
  if (bundledVecPath === undefined) {
    bundledVecPath = null;
    const os = process.platform === "win32" ? "windows" : process.platform;
    const suffix = process.platform === "win32" ? "dll" : process.platform === "darwin" ? "dylib" : "so";
    const coreRoot = fileURLToPath(new URL("../../", import.meta.url));
    const roots = [join(coreRoot, "node_modules"), ...(basename(dirname(resolve(coreRoot))) === "packages" ? [join(coreRoot, "..", "..", "node_modules")] : [])];
    for (const root of roots) {
      const build = join(root, `sqlite-vec-${os}-${process.arch}`, `vec0.${suffix}`);
      if (existsSync(join(root, "sqlite-vec", "package.json")) && existsSync(build)) {
        bundledVecPath = resolve(build);
        break;
      }
    }
  }
  return bundledVecPath ?? undefined;
}

function tryEnableSqliteVec(db: DatabaseSync, env: NodeJS.ProcessEnv = process.env): SqliteVecStatus {
  const configured = sqliteVecExtensionPath(env);
  // "off": vectors are compared in JS, as on a platform the package has no build for (#317).
  if (configured === "off") return { available: false, error: "turned off (MINDSTONE_SQLITE_VEC_EXTENSION=off)" };
  const extensionPath = configured ?? bundledSqliteVecPath();
  try {
    if (extensionPath) {
      db.enableLoadExtension(true);
      db.loadExtension(extensionPath);
    }
    const row = db.prepare("SELECT vec_version() AS version").get() as { version?: string };
    return { available: true, version: row.version, extensionPath };
  } catch (error) {
    return {
      available: false,
      extensionPath,
      error: error instanceof Error ? error.message : String(error),
    };
  } finally {
    try {
      db.enableLoadExtension(false);
    } catch {
      // Some builds may not allow toggling extension loading after a failed probe.
    }
  }
}

export function getSqliteVecStatus(paths: MindStoneRuntimePaths = runtimePathsFromEnv(), env: NodeJS.ProcessEnv = process.env): SqliteVecStatus {
  const databasePath = sqliteMemoryDatabasePath(paths);
  const db = openDatabase(databasePath);
  try {
    return tryEnableSqliteVec(db, env);
  } finally {
    db.close();
  }
}

/** Whether sqlite-vec is loaded on a connection, tried on its first vector search (#317). */
const vecLoaded = new WeakMap<DatabaseSync, boolean>();

/**
 * How long a write made on the gateway's own thread waits for the lock (#317 review): the turn's
 * index update and a memory file the gateway wrote. Waiting is synchronous and holds the event loop,
 * so it is short. A rebuild pauses longer than SQLite's lock-retry interval between batches, so a
 * waiting write gets in; a turn update that still times out is retried by the gateway's queue, and
 * failing that is indexed by that session's next turn, a backfill or a rebuild (the doctor counts it).
 */
export const MEMORY_GATEWAY_BUSY_TIMEOUT_MS = 500;

function openDatabase(path: string, options: { busyTimeoutMs?: number } = {}): DatabaseSync {
  mkdirSync(dirname(path), { recursive: true });
  // Extensions may be loaded (sqlite-vec, #317), but only by tryEnableSqliteVec, which turns loading
  // on for its one load and off again. allowExtension leaves it on, so it is turned off here at once:
  // a connection that never runs a vector search can't load anything.
  const db = new DatabaseSync(path, { allowExtension: true });
  db.enableLoadExtension(false);
  // Live indexing and recall share the file (#106): wait for a lock rather than fail. First, so the
  // journal-mode pragma waits too: it fails at once while another connection checkpoints on close (#317).
  db.exec(`PRAGMA busy_timeout = ${Math.max(0, Math.floor(options.busyTimeoutMs ?? 5000))}`);
  db.exec("PRAGMA journal_mode = WAL");
  db.exec("PRAGMA foreign_keys = ON");
  return db;
}

function sqliteVecOn(db: DatabaseSync): boolean {
  let loaded = vecLoaded.get(db);
  if (loaded === undefined) {
    loaded = tryEnableSqliteVec(db).available;
    vecLoaded.set(db, loaded);
  }
  return loaded;
}

function fileSize(path: string): number {
  try {
    return existsSync(path) ? statSync(path).size : 0;
  } catch {
    return 0;
  }
}

function pragmaNumber(db: DatabaseSync, statement: string): number {
  const row = db.prepare(statement).get() as Record<string, unknown> | undefined;
  const value = row ? Object.values(row)[0] : 0;
  const numeric = Number(value ?? 0);
  return Number.isFinite(numeric) ? numeric : 0;
}

function readBloatStats(db: DatabaseSync, databasePath: string): SqliteMemoryBloatStats {
  const pageSize = pragmaNumber(db, "PRAGMA page_size");
  const pageCount = pragmaNumber(db, "PRAGMA page_count");
  const freelistCount = pragmaNumber(db, "PRAGMA freelist_count");
  return {
    databaseBytes: fileSize(databasePath),
    walBytes: fileSize(`${databasePath}-wal`),
    shmBytes: fileSize(`${databasePath}-shm`),
    pageSize,
    pageCount,
    freelistCount,
    estimatedFreeBytes: pageSize * freelistCount,
  };
}

function readIndexCounts(db: DatabaseSync, databasePath: string): Pick<SqliteMemoryIndexStats, "sources" | "chunks" | "embeddedChunks" | "duplicateTextChunks" | "bloat"> {
  const sources = db.prepare("SELECT count(*) AS count FROM memory_sources").get() as { count: number };
  const chunks = db.prepare("SELECT count(*) AS count FROM memory_chunks").get() as { count: number };
  const embeddedChunks = db.prepare("SELECT count(*) AS count FROM memory_chunks WHERE embedding_json IS NOT NULL").get() as { count: number };
  const textDedup = db.prepare("SELECT count(*) AS chunks, count(DISTINCT trim(text)) AS uniqueChunks FROM memory_chunks").get() as { chunks: number; uniqueChunks: number };
  return {
    sources: Number(sources.count ?? 0),
    chunks: Number(chunks.count ?? 0),
    embeddedChunks: Number(embeddedChunks.count ?? 0),
    duplicateTextChunks: Math.max(0, Number(textDedup.chunks ?? 0) - Number(textDedup.uniqueChunks ?? 0)),
    bloat: readBloatStats(db, databasePath),
  };
}

/** reconcile false: the search index's tables are made but not filled in (the doctor counts what is missing). */
function initializeSchema(db: DatabaseSync, options: { reconcile?: boolean } = {}): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS memory_sources (
      id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      path TEXT,
      title TEXT,
      timestamp TEXT,
      content_hash TEXT NOT NULL,
      metadata_json TEXT,
      updated_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS memory_chunks (
      chunk_id TEXT PRIMARY KEY,
      source_id TEXT NOT NULL REFERENCES memory_sources(id) ON DELETE CASCADE,
      kind TEXT NOT NULL,
      path TEXT,
      title TEXT,
      ordinal INTEGER NOT NULL,
      text TEXT NOT NULL,
      token_estimate INTEGER NOT NULL,
      embedding_json TEXT,
      metadata_json TEXT,
      updated_at TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_memory_chunks_source ON memory_chunks(source_id);
    CREATE INDEX IF NOT EXISTS idx_memory_chunks_kind ON memory_chunks(kind);
    CREATE INDEX IF NOT EXISTS idx_memory_sources_kind ON memory_sources(kind);
  `);
  // Which embedding model made each chunk's vector (#140): vectors from
  // another model, or of another size, are never compared with a query's.
  const columns = db.prepare("PRAGMA table_info(memory_chunks)").all() as Array<{ name: string }>;
  if (!columns.some((column) => column.name === "embedding_spec")) {
    db.exec("ALTER TABLE memory_chunks ADD COLUMN embedding_spec TEXT");
  }
  // Chunks an embedding model refused on their own, and how often (#170): after
  // MEMORY_EMBED_SKIP_AFTER, not sent to that model again while the text is the same.
  db.exec(`
    CREATE TABLE IF NOT EXISTS memory_embed_rejections (
      chunk_id TEXT NOT NULL,
      spec TEXT NOT NULL,
      text TEXT NOT NULL,
      failures INTEGER NOT NULL,
      reason TEXT,
      updated_at TEXT NOT NULL,
      PRIMARY KEY (chunk_id, spec)
    );
  `);
  initializeSearchIndex(db, options);
}

/**
 * The search index over every chunk (#317), in place of the newest-5,000-row window:
 * - memory_search: one narrow row per chunk with what search filters and ranks by (kind, scope,
 *   the source's stored date, the vector as float32 and its model). Its integer id never changes,
 *   VACUUM included, so it keys the FTS table; memory_chunks' rowid can change on VACUUM.
 * - memory_fts: a contentless FTS5 table (no second copy of the text) over each chunk's words as
 *   recall counts them (words()), so a chunk's FTS matches are exactly the query words it holds.
 * Triggers keep it in line with memory_chunks however a row changes (re-index, prune, maintenance, a
 * source's cascade, an older version, a hand edit): a chunk deleted, or its text, metadata, kind or
 * source changed, loses its search rows; a changed vector or model updates the row's model and drops
 * its float32 copy; a source's date is copied. Rows are added in JS, where the words and the vector
 * are made (addSearchRow): by indexDocument, and on each open for any chunk without one (reconcile).
 */
function initializeSearchIndex(db: DatabaseSync, options: { reconcile?: boolean }): void {
  const fts = ftsAvailable(db);
  db.exec(`
    CREATE TABLE IF NOT EXISTS memory_search (
      id INTEGER PRIMARY KEY,
      chunk_id TEXT NOT NULL UNIQUE,
      source_id TEXT NOT NULL,
      kind TEXT NOT NULL,
      scope_json TEXT,
      source_ts TEXT,
      spec TEXT,
      embedding BLOB
    );
    CREATE INDEX IF NOT EXISTS idx_memory_search_source ON memory_search(source_id);
    CREATE INDEX IF NOT EXISTS idx_memory_search_day ON memory_search(julianday(source_ts));
    CREATE INDEX IF NOT EXISTS idx_memory_search_stale ON memory_search(id) WHERE embedding IS NULL AND spec IS NOT NULL;
    ${fts ? `CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(words, content='', contentless_delete=1, tokenize="unicode61 tokenchars '_+-'");` : ""}
    CREATE TRIGGER IF NOT EXISTS memory_chunks_search_delete AFTER DELETE ON memory_chunks BEGIN
      ${fts ? "DELETE FROM memory_fts WHERE rowid IN (SELECT id FROM memory_search WHERE chunk_id = old.chunk_id);" : ""}
      DELETE FROM memory_search WHERE chunk_id = old.chunk_id;
    END;
    CREATE TRIGGER IF NOT EXISTS memory_chunks_search_rewrite AFTER UPDATE OF text, metadata_json, kind, source_id ON memory_chunks BEGIN
      ${fts ? "DELETE FROM memory_fts WHERE rowid IN (SELECT id FROM memory_search WHERE chunk_id = old.chunk_id);" : ""}
      DELETE FROM memory_search WHERE chunk_id = old.chunk_id;
    END;
    CREATE TRIGGER IF NOT EXISTS memory_chunks_search_vector AFTER UPDATE OF embedding_json, embedding_spec ON memory_chunks BEGIN
      UPDATE memory_search SET spec = new.embedding_spec, embedding = CASE WHEN new.embedding_json IS old.embedding_json THEN embedding ELSE NULL END
      WHERE chunk_id = new.chunk_id;
    END;
    CREATE TRIGGER IF NOT EXISTS memory_sources_search_date AFTER UPDATE OF timestamp ON memory_sources BEGIN
      UPDATE memory_search SET source_ts = CASE
        WHEN new.timestamp GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*' AND julianday(new.timestamp) IS NOT NULL
        THEN strftime('%Y-%m-%dT%H:%M:%fZ', new.timestamp) ELSE NULL END
      WHERE source_id = new.id;
    END;
  `);
  if (options.reconcile === false) return;
  try {
    reconcileSearchIndex(db);
  } catch (error) {
    // A lock held past busy_timeout (another process building it): searched as it is, finished on a later open.
    console.warn(`[mindstone] the memory search index could not be brought up to date yet: ${error instanceof Error ? error.message : String(error)}`);
  }
}

let ftsCompiled: boolean | undefined;
/** FTS5 is in the SQLite Node bundles; without it, a word search reads every chunk (no window, just slower). */
function ftsAvailable(db: DatabaseSync): boolean {
  ftsCompiled ??= Boolean(db.prepare("SELECT 1 AS present FROM pragma_compile_options WHERE compile_options = 'ENABLE_FTS5'").get());
  return ftsCompiled;
}

/** Word search through FTS5: off with MINDSTONE_MEMORY_FTS=off, which reads every chunk instead (the no-FTS5 path, for tests and timing). */
function ftsSearchOn(db: DatabaseSync): boolean {
  return process.env.MINDSTONE_MEMORY_FTS !== "off" && ftsAvailable(db);
}

/** A chunk's words as recall counts them, space-separated, for the FTS table. */
function ftsWords(text: string): string {
  return [...words(text)].join(" ");
}

/**
 * A source's date as the search index stores it: the ISO instant, or null for one that isn't a date.
 * Normalized here, never left to SQLite: "now" (or any date SQLite reads as moving) in the julianday
 * index fails the insert ("non-deterministic use of julianday() in an index"), and with it the whole
 * index update. A null date is dated by record-date.ts's rule, as a memory file is.
 */
function storedDate(value: string | null | undefined): string | null {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}/.test(value.trim())) return null;
  let text = value.trim();
  // A date-time with no zone is UTC, as SQLite (and the date trigger) read it; Date.parse would
  // read it as local time (#317 review round 2).
  if (/^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/.test(text)) text = `${text.replace(" ", "T")}Z`;
  const at = Date.parse(text);
  return Number.isFinite(at) ? new Date(at).toISOString() : null;
}

/** A vector as the float32 blob sqlite-vec reads; null when there is none. */
function vectorBlob(embedding: number[] | undefined): Uint8Array | null {
  return embedding?.length ? new Uint8Array(Float32Array.from(embedding).buffer) : null;
}

function blobVector(blob: Uint8Array | null | undefined): Float32Array | undefined {
  if (!blob || blob.byteLength === 0 || blob.byteLength % 4 !== 0) return undefined;
  // A copy: the blob's own buffer may not be 4-byte aligned.
  return new Float32Array(new Uint8Array(blob).buffer);
}

type SearchRow = {
  chunkId: string;
  sourceId: string;
  kind: string;
  text: string;
  scope: unknown;
  sourceTimestamp: string | null | undefined;
  embeddingJson?: string | null;
  spec?: string | null;
};

type SearchRowStatements = { dropWords?: StatementSync; dropRow: StatementSync; insert: StatementSync; addWords?: StatementSync };
/** addSearchRow's statements, prepared once a connection (a backfill adds one row per chunk). */
const searchRowStatements = new WeakMap<DatabaseSync, SearchRowStatements>();

/** The chunk's search rows: any left over for its id are replaced. Inside the caller's transaction. */
function addSearchRow(db: DatabaseSync, row: SearchRow): void {
  let statements = searchRowStatements.get(db);
  if (!statements) {
    const fts = ftsAvailable(db);
    statements = {
      dropWords: fts ? db.prepare("DELETE FROM memory_fts WHERE rowid IN (SELECT id FROM memory_search WHERE chunk_id = ?)") : undefined,
      dropRow: db.prepare("DELETE FROM memory_search WHERE chunk_id = ?"),
      insert: db.prepare("INSERT INTO memory_search (chunk_id, source_id, kind, scope_json, source_ts, spec, embedding) VALUES (?, ?, ?, ?, ?, ?, ?)"),
      addWords: fts ? db.prepare("INSERT INTO memory_fts (rowid, words) VALUES (?, ?)") : undefined,
    };
    searchRowStatements.set(db, statements);
  }
  statements.dropWords?.run(row.chunkId);
  statements.dropRow.run(row.chunkId);
  const embedding = vectorBlob(parseEmbedding(row.embeddingJson ?? undefined));
  const inserted = statements.insert.run(
    row.chunkId,
    row.sourceId,
    row.kind,
    row.scope === undefined || row.scope === null ? null : JSON.stringify(row.scope),
    storedDate(row.sourceTimestamp),
    embedding ? row.spec ?? null : null,
    embedding,
  );
  statements.addWords?.run(inserted.lastInsertRowid, ftsWords(row.text));
}

/** How many chunks the migration indexes per transaction: an interrupted one keeps what it committed. */
const SEARCH_INDEX_BATCH = 1000;

/**
 * Brings memory_search and memory_fts in line with memory_chunks (#317), on every open: on a store
 * from before them, or after a chunk's row was dropped by a trigger (its text or metadata changed
 * outside indexDocument), every chunk without a search row gets one, a batch a transaction, and rows
 * whose chunk is gone are dropped; a row whose float32 vector a changed vector cleared gets it again.
 * Idempotent, and safe to interrupt: the next open goes on from what was committed. Cheap when
 * nothing is missing: two counts and a count over a partial index.
 */
function reconcileSearchIndex(db: DatabaseSync): { added: number; removed: number; vectors: number } {
  const counts = db.prepare(`
    SELECT (SELECT count(*) FROM memory_chunks) AS chunks, (SELECT count(*) FROM memory_search) AS indexed,
           (SELECT count(*) FROM memory_search WHERE embedding IS NULL AND spec IS NOT NULL) AS stale
  `).get() as { chunks: number; indexed: number; stale: number };
  const vectors = Number(counts.stale) > 0 ? refillSearchVectors(db) : 0;
  if (Number(counts.chunks) === Number(counts.indexed)) return { added: 0, removed: 0, vectors };
  const fts = ftsAvailable(db);
  let removed = 0;
  const orphans = db.prepare("SELECT id FROM memory_search s WHERE NOT EXISTS (SELECT 1 FROM memory_chunks c WHERE c.chunk_id = s.chunk_id)").all() as Array<{ id: number }>;
  if (orphans.length) {
    db.exec("BEGIN IMMEDIATE");
    try {
      for (const { id } of orphans) {
        if (fts) db.prepare("DELETE FROM memory_fts WHERE rowid = ?").run(id);
        removed += Number(db.prepare("DELETE FROM memory_search WHERE id = ?").run(id).changes);
      }
      db.exec("COMMIT");
    } catch (error) {
      if (db.isTransaction) db.exec("ROLLBACK");
      throw error;
    }
  }
  let added = 0;
  let after = 0;
  const missing = db.prepare(`
    SELECT c.rowid AS rowid, c.chunk_id, c.source_id, c.kind, c.text, c.metadata_json, c.embedding_json, c.embedding_spec, src.timestamp AS source_ts
    FROM memory_chunks c LEFT JOIN memory_sources src ON src.id = c.source_id
    WHERE c.rowid > ? AND NOT EXISTS (SELECT 1 FROM memory_search s WHERE s.chunk_id = c.chunk_id)
    ORDER BY c.rowid LIMIT ${SEARCH_INDEX_BATCH}
  `);
  for (;;) {
    const rows = missing.all(after) as Array<{ rowid: number; chunk_id: string; source_id: string; kind: string; text: string; metadata_json?: string | null; embedding_json?: string | null; embedding_spec?: string | null; source_ts?: string | null }>;
    if (rows.length === 0) break;
    db.exec("BEGIN IMMEDIATE");
    try {
      for (const row of rows) {
        let scope: unknown;
        try {
          scope = row.metadata_json ? (JSON.parse(row.metadata_json) as Record<string, unknown>).scope : undefined;
        } catch {
          // Not JSON: the old filter left such a row out; #inScope still does.
          scope = undefined;
        }
        addSearchRow(db, { chunkId: row.chunk_id, sourceId: row.source_id, kind: row.kind, text: row.text, scope, sourceTimestamp: row.source_ts, embeddingJson: row.embedding_json, spec: row.embedding_spec });
        added += 1;
      }
      db.exec("COMMIT");
    } catch (error) {
      if (db.isTransaction) db.exec("ROLLBACK");
      throw error;
    }
    after = Number(rows[rows.length - 1]!.rowid);
  }
  return { added, removed, vectors };
}

/** Rows whose float32 vector was cleared by a vector changed outside the embedder's path get it from the chunk's JSON again. */
function refillSearchVectors(db: DatabaseSync): number {
  const rows = db.prepare(`
    SELECT s.id AS id, c.embedding_json AS json, c.embedding_spec AS spec
    FROM memory_search s JOIN memory_chunks c ON c.chunk_id = s.chunk_id
    WHERE s.embedding IS NULL AND s.spec IS NOT NULL
  `).all() as Array<{ id: number; json?: string | null; spec?: string | null }>;
  const update = db.prepare("UPDATE memory_search SET embedding = ?, spec = ? WHERE id = ?");
  db.exec("BEGIN IMMEDIATE");
  try {
    for (const row of rows) {
      const blob = vectorBlob(parseEmbedding(row.json ?? undefined));
      update.run(blob, blob ? row.spec ?? null : null, row.id);
    }
    db.exec("COMMIT");
  } catch (error) {
    if (db.isTransaction) db.exec("ROLLBACK");
    throw error;
  }
  return rows.length;
}

/** An ISO time `ms` before now, for a comparison with updated_at; only ever a toISOString() result, so safe inline. */
const isoBefore = (ms: number) => `'${new Date(Date.now() - ms).toISOString()}'`;
/**
 * SQL: skipped for the model (the first parameter), as reported: this chunk (memory_chunks) was
 * refused MEMORY_EMBED_SKIP_AFTER times, text unchanged, however long ago (#170 review 3): after a day
 * it is tried again (heldBackForSpec), and only a refusal then starts its count again.
 */
const skippedForSpec = () => `EXISTS (
  SELECT 1 FROM memory_embed_rejections r
  WHERE r.chunk_id = memory_chunks.chunk_id AND r.spec = ? AND r.text = memory_chunks.text
    AND r.failures >= ${MEMORY_EMBED_SKIP_AFTER}
)`;
/**
 * SQL: not sent to the model (the first parameter) now: refused less than MEMORY_EMBED_REFUSAL_SPACING_MS
 * ago (so a turn's update doesn't send it again on every turn, #170 review 2), or skipped less than
 * MEMORY_EMBED_SKIP_RETRY_MS ago. A time ahead of now (a clock set back since) holds nothing back (#170 review 3).
 */
const heldBackForSpec = () => `EXISTS (
  SELECT 1 FROM memory_embed_rejections r
  WHERE r.chunk_id = memory_chunks.chunk_id AND r.spec = ? AND r.text = memory_chunks.text
    AND r.updated_at <= ${isoBefore(0)}
    AND (r.updated_at > ${isoBefore(MEMORY_EMBED_REFUSAL_SPACING_MS)}
      OR (r.failures >= ${MEMORY_EMBED_SKIP_AFTER} AND r.updated_at > ${isoBefore(MEMORY_EMBED_SKIP_RETRY_MS)}))
)`;
/** Refusal records whose chunk is gone or whose text has changed: they no longer count, and the old text shouldn't stay (#170 review 2). */
const STALE_REJECTIONS = `FROM memory_embed_rejections WHERE NOT EXISTS (
  SELECT 1 FROM memory_chunks c WHERE c.chunk_id = memory_embed_rejections.chunk_id AND c.text = memory_embed_rejections.text
)`;
/** Drops them, writing only when there are any (a write waits for another run's lock, #170 review 3). */
function dropStaleRejections(db: DatabaseSync): void {
  if (db.prepare(`SELECT 1 AS present ${STALE_REJECTIONS} LIMIT 1`).get()) db.exec(`DELETE ${STALE_REJECTIONS}`);
}
/** SQL: the model (the first parameter) refused this chunk before, text unchanged: such chunks go last, so they can't head every run (#170). */
const REFUSED_BEFORE = `EXISTS (
  SELECT 1 FROM memory_embed_rejections r
  WHERE r.chunk_id = memory_chunks.chunk_id AND r.spec = ? AND r.text = memory_chunks.text
)`;

/** How many chunks have a vector, and how many of those another model made (or an unrecorded one). */
export function sqliteMemoryEmbeddingMix(
  spec: string,
  paths: MindStoneRuntimePaths = runtimePathsFromEnv(),
): { embedded: number; otherModel: number; skipped: number } {
  const databasePath = sqliteMemoryDatabasePath(paths);
  if (!existsSync(databasePath)) return { embedded: 0, otherModel: 0, skipped: 0 };
  const db = openDatabase(databasePath);
  try {
    initializeSchema(db);
    // otherModel: another model's chunks still to be embedded again with this one, so not the ones
    // this model refused MEMORY_EMBED_SKIP_AFTER times (skipped, below) (#170 review).
    const row = db.prepare(`
      SELECT count(*) AS embedded,
             sum(CASE WHEN (embedding_spec IS NULL OR embedding_spec != ?) AND NOT ${skippedForSpec()} THEN 1 ELSE 0 END) AS otherModel
      FROM memory_chunks WHERE embedding_json IS NOT NULL
    `).get(spec, spec) as { embedded: number; otherModel: number | null };
    // Chunks this model refused MEMORY_EMBED_SKIP_AFTER times: found by their words only (#170).
    const skipped = db.prepare(`SELECT count(*) AS n FROM memory_chunks WHERE ${skippedForSpec()}`).get(spec) as { n: number };
    return { embedded: Number(row.embedded ?? 0), otherModel: Number(row.otherModel ?? 0), skipped: Number(skipped.n ?? 0) };
  } finally {
    db.close();
  }
}

function words(text: string): Set<string> {
  return new Set(
    text
      .toLowerCase()
      .split(/[^a-z0-9_+-]+/g)
      .map((word) => word.trim())
      .filter((word) => word.length >= 3),
  );
}

function lexicalScore(query: string, text: string): number {
  const queryWords = words(query);
  if (queryWords.size === 0) return 0;
  const textWords = words(text);
  let matches = 0;
  for (const word of queryWords) {
    if (textWords.has(word)) matches += 1;
  }
  return matches / queryWords.size;
}

function parseEmbedding(value: string | undefined): number[] | undefined {
  if (!value) return undefined;
  try {
    const parsed = JSON.parse(value) as unknown;
    if (!Array.isArray(parsed)) return undefined;
    const embedding = parsed.map((entry) => Number(entry));
    return embedding.length > 0 && embedding.every((entry) => Number.isFinite(entry)) ? embedding : undefined;
  } catch {
    return undefined;
  }
}

function cosineSimilarity(a: number[], b: number[]): number {
  // Vectors of different sizes come from different models: no similarity (#140).
  if (a.length !== b.length) return 0;
  const length = a.length;
  if (length === 0) return 0;
  let dot = 0;
  let normA = 0;
  let normB = 0;
  for (let index = 0; index < length; index += 1) {
    dot += a[index] * b[index];
    normA += a[index] * a[index];
    normB += b[index] * b[index];
  }
  if (normA === 0 || normB === 0) return 0;
  return dot / (Math.sqrt(normA) * Math.sqrt(normB));
}

function chunkText(text: string, maxChars = DEFAULT_CHUNK_CHARS, overlapChars = DEFAULT_OVERLAP_CHARS): string[] {
  const normalized = text.replace(/\r\n/g, "\n").trim();
  if (!normalized) return [];
  if (normalized.length <= maxChars) return [normalized];

  const chunks: string[] = [];
  let offset = 0;
  while (offset < normalized.length) {
    let end = Math.min(normalized.length, offset + maxChars);
    if (end < normalized.length) {
      const paragraphBreak = normalized.lastIndexOf("\n\n", end);
      const sentenceBreak = normalized.lastIndexOf(". ", end);
      const candidate = Math.max(paragraphBreak, sentenceBreak);
      if (candidate > offset + Math.floor(maxChars * 0.5)) end = candidate + (candidate === sentenceBreak ? 1 : 0);
    }
    const chunk = normalized.slice(offset, end).trim();
    if (chunk) chunks.push(chunk);
    if (end >= normalized.length) break;
    offset = Math.max(end - overlapChars, offset + 1);
  }
  return chunks;
}

/**
 * Whether a user turn was the owner's (#61/#62). New connector entries record
 * `ownerTurn`. Older ones are judged by today's rule where they can be: a
 * direct message from one of the connector's ownerSenders. A channel turn
 * that recorded ownerTurn (isConnectorOwnerTurn: the owner in an
 * ownerChannels channel) keeps what it recorded. An older channel turn with
 * nothing recorded is never re-judged by today's ownerChannels: the list
 * may name a channel that had other members when that turn was written, so
 * it stays non-owner. Older email
 * entries never count, because nothing recorded whether the From header was
 * authenticated. Non-connector surfaces (webchat, REST, CLI, App Engine) are
 * the owner's own; App Engine tenants are separated by scope. A Console
 * user's turn (#103) is never the owner's: new entries record `ownerTurn`,
 * and older ones are known by their non-owner session key.
 */
function userTurnIsOwner(entry: TranscriptEntry, config: MindStoneConfig | undefined): boolean {
  if (typeof entry.metadata?.ownerTurn === "boolean") return entry.metadata.ownerTurn;
  if (entry.sessionKey?.includes(":non-owner%3A")) return false;
  const substrate = entry.source?.substrate ?? "";
  if (!substrate.startsWith("connector:")) return true;
  const connectorId = substrate.slice("connector:".length);
  if (connectorId === "email") return false;
  return isOwnerDirectMessage(
    { text: entry.text ?? "", chatType: entry.source?.chatType as never, senderId: entry.source?.senderId },
    connectorOwnerSenders(config, connectorId),
  );
}

function recordScope(value: unknown): Record<string, string> | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const scope = Object.fromEntries(
    Object.entries(value as Record<string, unknown>).filter((pair): pair is [string, string] => typeof pair[1] === "string" && pair[1] !== ""),
  );
  return Object.keys(scope).length ? scope : undefined;
}

/**
 * Every transcript entry as a memory document, labelled with where it came
 * from (#62): surface, chat type, sender, tenant scope and audience.
 * - Scope comes from the entry itself, else from its run (runId), else from
 *   the user turn it follows, so a tenant's run, reply and events included,
 *   is recalled only at that exact scope.
 * - A non-owner user turn, and every entry after it up to the next owner turn
 *   (the reply to it), is audience "non_owner" and is left out unless
 *   includeNonOwner is set.
 */
/** Runtime bookkeeping events left out of the recall index (#106). */
const BOOKKEEPING_EVENTS = new Set([
  "memory_recall_injected",
  "memory_recall_check",
  "memory_invariants_injected",
  "memory_index_injected",
  "identity_formation_prompted",
  "handoff_replayed",
  "context_window_pruned",
  // Pi's compaction record on the pi-session route (#510): about the session, not said in it.
  "pi_compaction",
  "auto_compact_warning",
  "routing_not_implemented",
  "setup_incomplete",
  "routing_failed",
  "abort_requested",
  "persona_proposal_dropped",
  "persona_proposal_narrowed",
  "skill_proposal_dropped",
  "persona_load_failed",
  "client_system_prompt_ignored",
  "approval_proposed",
  "approval_decided",
  "auto_compact_required",
  "post_compact_maintenance",
  "persona_activated",
  "persona_deactivated",
  "pack_installed",
  "runner_stream_event",
  // A connector's quoted channel history (Synapse contextMessages): other
  // people's words, never the owner's memory.
  "connector_context",
  // A delegation's record (#177): it quotes the task, which recalled would come back as a second copy
  // of the conversation that wrote it.
  "delegated",
  // Learning from the turn (#317 phase 2): the decision's record is about the turn, not said in it;
  // a learned memory is recalled from its own file.
  "memory_decision",
  // The working note's update record (#201): ops, item ids and models, about the conversation, not said in it.
  "working_note_update",
  // Experiential weighting (#188): the agent's feedback call and the use check's record, ids and labels only.
  "agent_memory_feedback",
  "memory_experiential_weighting",
  // What the agent's memory search showed or its read opened (#188, MEMORY_TOOL_FOUND_EVENT): ids only.
  "memory_tool_found",
]);

/** Workflow bookkeeping (workflow_selected, workflow_failed, …) is left out too. */
function isBookkeepingEvent(entry: TranscriptEntry): boolean {
  const event = String(entry.metadata?.event ?? "");
  return BOOKKEEPING_EVENTS.has(event) || event.startsWith("workflow_");
}

/**
 * An entry written for someone other than the owner, whatever its role (#106
 * review): new entries record `ownerTurn`, older ones carry a non-owner
 * session key. /v1/responses stores a caller's leading assistant and system
 * items before its user item, so the user turn alone can't decide this.
 */
function entryIsNonOwner(entry: TranscriptEntry): boolean {
  return entry.metadata?.ownerTurn === false || Boolean(entry.sessionKey?.includes(":non-owner%3A"));
}

/**
 * A delegated agent's session (#177): `<parent session key>:mindstone-delegate:<id>`. Its turns are
 * never indexed for recall: the task is the parent conversation's own content, so recalling it would
 * bring the parent's conversation back a second time. The parent's `delegated` event is the record.
 */
export const DELEGATE_SESSION_MARKER = ":mindstone-delegate:";

export function isDelegateSessionKey(sessionKey: string | undefined): boolean {
  return typeof sessionKey === "string" && sessionKey.includes(DELEGATE_SESSION_MARKER);
}

function transcriptDocuments(paths: MindStoneRuntimePaths, options: { includeNonOwner?: boolean; config?: MindStoneConfig; onlyFile?: string } = {}): MemoryDocument[] {
  if (!existsSync(paths.transcriptDir) || !statSync(paths.transcriptDir).isDirectory()) return [];
  const docs: MemoryDocument[] = [];
  for (const name of readdirSync(paths.transcriptDir).sort()) {
    if (!name.endsWith(".jsonl")) continue;
    if (options.onlyFile !== undefined && name !== options.onlyFile) continue;
    const path = join(paths.transcriptDir, name);
    const lines = readFileSync(path, "utf-8").split(/\r?\n/).filter((line) => line.trim().length > 0);
    const entries: Array<{ entry: TranscriptEntry; index: number }> = [];
    lines.forEach((line, index) => {
      try {
        entries.push({ entry: JSON.parse(line) as TranscriptEntry, index });
      } catch {
        // Malformed lines are skipped.
      }
    });
    // A user turn sets the audience and scope for itself and the entries after
    // it (its reply, events) until the next user turn. Scope comes from each
    // turn, never from elsewhere in the file: one scoped run in a session must
    // not relabel the rest of it.
    const runScopes = new Map<string, Record<string, string>>();
    for (const { entry } of entries) {
      const scope = recordScope(entry.metadata?.scope);
      if (scope && entry.runId && !runScopes.has(entry.runId)) runScopes.set(entry.runId, scope);
    }
    let audience: "owner" | "non_owner" = "owner";
    let turnScope: Record<string, string> | undefined;
    for (const { entry, index } of entries) {
      if (isDelegateSessionKey(entry.sessionKey)) continue;
      if (entry.role === "user") {
        audience = userTurnIsOwner(entry, options.config) ? "owner" : "non_owner";
        turnScope = recordScope(entry.metadata?.scope);
      }
      const scope = recordScope(entry.metadata?.scope) ?? (entry.runId ? runScopes.get(entry.runId) : undefined) ?? turnScope;
      const entryAudience = entryIsNonOwner(entry) ? "non_owner" : audience;
      if (entryAudience === "non_owner" && !options.includeNonOwner) continue;
      // A client's system prompt is an instruction to that chat, not something said in it.
      if (entry.role === "system") continue;
      // The runtime's bookkeeping events ("Injected 3 recalled memory
      // chunks", "identity formation prompted") aren't the conversation:
      // recalling them would feed recall back into itself (#106). Tool
      // activity and other events stay recallable.
      if (entry.role === "event" && isBookkeepingEvent(entry)) continue;
      // A reply's runtime notes (where to approve, why a proposal wasn't saved) are about that turn,
      // not something said in it: recalled into another chat, the model copies them (#307).
      const said = entry.role === "assistant" && entry.text ? stripGatewayNotes(entry.text) : entry.text;
      const text = said?.trim() ? redactSecrets(said.trim()) : undefined;
      if (!text) continue;
      const sourceParts = [entry.source?.substrate, entry.source?.channel, entry.source?.chatType].filter(Boolean).join("/");
      docs.push({
        id: `transcript:${name}:${entry.id || index}`,
        kind: "transcript",
        text,
        path,
        title: `${entry.sessionKey} ${entry.role} ${entry.timestamp}`,
        timestamp: entry.timestamp,
        metadata: {
          relativePath: relative(agentDataDir(paths), path),
          file: basename(path),
          line: index + 1,
          role: entry.role,
          sessionKey: entry.sessionKey,
          agentId: entry.agentId,
          source: sourceParts || undefined,
          surface: entry.source?.substrate,
          chatType: entry.source?.chatType,
          senderId: entry.source?.senderId,
          audience: entryAudience,
          ...(scope ? { scope } : {}),
          runId: entry.runId,
          event: entry.metadata?.event,
        },
      });
    }
  }
  return docs;
}

function preservedChunkEmbeddings(db: DatabaseSync, sourceId: string): Map<string, { json: string; spec: string | null }> {
  const rows = db.prepare("SELECT text, embedding_json, embedding_spec FROM memory_chunks WHERE source_id = ? AND embedding_json IS NOT NULL").all(sourceId) as Array<{ text: string; embedding_json?: string; embedding_spec?: string | null }>;
  const output = new Map<string, { json: string; spec: string | null }>();
  for (const row of rows) {
    if (!row.embedding_json || !parseEmbedding(row.embedding_json)) continue;
    const key = hashText(row.text.trim());
    // The model travels with the vector, so a kept vector is never taken for the current model's.
    if (!output.has(key)) output.set(key, { json: row.embedding_json, spec: row.embedding_spec ?? null });
  }
  return output;
}

function indexDocument(db: DatabaseSync, document: MemoryDocument): { chunksIndexed: number; chunkEmbeddingsPreserved: number } {
  const now = new Date().toISOString();
  const contentHash = hashText(document.text);
  const preservedEmbeddings = preservedChunkEmbeddings(db, document.id);
  db.prepare(`
    INSERT INTO memory_sources (id, kind, path, title, timestamp, content_hash, metadata_json, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET
      kind = excluded.kind,
      path = excluded.path,
      title = excluded.title,
      timestamp = excluded.timestamp,
      content_hash = excluded.content_hash,
      metadata_json = excluded.metadata_json,
      updated_at = excluded.updated_at
  `).run(
    document.id,
    document.kind,
    document.path ?? null,
    document.title ?? null,
    document.timestamp ?? null,
    contentHash,
    JSON.stringify(document.metadata ?? {}),
    now,
  );
  db.prepare("DELETE FROM memory_chunks WHERE source_id = ?").run(document.id);

  const insertChunk = db.prepare(`
    INSERT INTO memory_chunks (chunk_id, source_id, kind, path, title, ordinal, text, token_estimate, embedding_json, embedding_spec, metadata_json, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `);
  const chunks = chunkText(document.text);
  let chunkEmbeddingsPreserved = 0;
  chunks.forEach((text, ordinal) => {
    const preservedEmbedding = preservedEmbeddings.get(hashText(text.trim()));
    if (preservedEmbedding) chunkEmbeddingsPreserved += 1;
    // Searchable now, by its words and (a kept vector) by meaning: the one path every write takes (#317).
    addSearchRow(db, {
      chunkId: `${document.id}#${ordinal}`,
      sourceId: document.id,
      kind: document.kind,
      text,
      scope: document.metadata?.scope,
      sourceTimestamp: document.timestamp,
      embeddingJson: preservedEmbedding?.json,
      spec: preservedEmbedding?.spec,
    });
    insertChunk.run(
      `${document.id}#${ordinal}`,
      document.id,
      document.kind,
      document.path ?? null,
      document.title ?? null,
      ordinal,
      text,
      estimatePromptTokens(text),
      preservedEmbedding?.json ?? null,
      preservedEmbedding?.spec ?? null,
      JSON.stringify({ ...(document.metadata ?? {}), sourceId: document.id }),
      now,
    );
  });
  return { chunksIndexed: chunks.length, chunkEmbeddingsPreserved };
}

export function backfillSqliteMemoryIndex(options: SqliteMemoryBackfillOptions = {}): SqliteMemoryBackfillResult {
  const paths = options.paths ?? runtimePathsFromEnv();
  const databasePath = sqliteMemoryDatabasePath(paths);
  const db = openDatabase(databasePath);
  initializeSchema(db);

  const fileDocuments = options.includeFileMemory === false ? [] : discoverFileMemoryDocuments({ config: options.config, paths });
  const transcriptDocs = options.includeTranscripts === false
    ? []
    : transcriptDocuments(paths, { includeNonOwner: options.config?.memory?.transcripts?.includeNonOwner === true, config: options.config });
  const documents = [...fileDocuments, ...transcriptDocs];
  let chunksIndexed = 0;
  let chunkEmbeddingsPreserved = 0;
  let transcriptSourcesPruned = 0;

  // IMMEDIATE: it reads, then writes, beside a running gateway (SQLITE_BUSY_SNAPSHOT otherwise, #317).
  db.exec("BEGIN IMMEDIATE");
  try {
    // Transcript sources this pass no longer produces (now excluded, or from a
    // deleted transcript) are removed, so a stricter rule also clears what an
    // earlier backfill indexed (#62).
    // Only transcript ids (a memory file can also have kind "transcript"), and
    // never when the transcript directory is missing: that is a moved or
    // unmounted directory, not a deleted history.
    // An empty directory where the index holds transcripts is treated like a
    // missing one (an unmounted volume leaves an empty mount point).
    const transcriptDirUsable =
      existsSync(paths.transcriptDir) &&
      statSync(paths.transcriptDir).isDirectory() &&
      readdirSync(paths.transcriptDir).some((name) => name.endsWith(".jsonl"));
    if (options.includeTranscripts !== false && transcriptDirUsable) {
      const keep = new Set(transcriptDocs.map((document) => document.id));
      const stale = (db.prepare("SELECT id FROM memory_sources WHERE kind = 'transcript' AND id LIKE 'transcript:%'").all() as Array<{ id: string }>)
        .map((row) => row.id)
        .filter((id) => !keep.has(id));
      const deleteChunks = db.prepare("DELETE FROM memory_chunks WHERE source_id = ?");
      const deleteSource = db.prepare("DELETE FROM memory_sources WHERE id = ?");
      for (const id of stale) {
        deleteChunks.run(id);
        deleteSource.run(id);
      }
      transcriptSourcesPruned = stale.length;
    }
    for (const document of documents) {
      const indexed = indexDocument(db, document);
      chunksIndexed += indexed.chunksIndexed;
      chunkEmbeddingsPreserved += indexed.chunkEmbeddingsPreserved;
    }
    db.exec("COMMIT");
  } catch (error) {
    db.exec("ROLLBACK");
    throw error;
  } finally {
    db.close();
  }

  return {
    databasePath,
    sourcesIndexed: documents.length,
    chunksIndexed,
    chunkEmbeddingsPreserved,
    fileDocuments: fileDocuments.length,
    transcriptDocuments: transcriptDocs.length,
    transcriptSourcesPruned,
  };
}

/** The memory files and transcripts the index is built from: the permanent record (#317). */
function recordDocuments(paths: MindStoneRuntimePaths, config: MindStoneConfig | undefined): { files: MemoryDocument[]; transcripts: MemoryDocument[] } {
  return {
    files: discoverFileMemoryDocuments({ config, paths }),
    transcripts: transcriptDocuments(paths, { includeNonOwner: config?.memory?.transcripts?.includeNonOwner === true, config }),
  };
}

/** A transcript folder that holds transcripts; a missing or empty one may be an unmounted volume (#62). */
function transcriptDirUsable(paths: MindStoneRuntimePaths): boolean {
  return existsSync(paths.transcriptDir)
    && statSync(paths.transcriptDir).isDirectory()
    && readdirSync(paths.transcriptDir).some((name) => name.endsWith(".jsonl"));
}

export type SqliteMemoryRebuildResult = {
  databasePath: string;
  fileDocuments: number;
  transcriptDocuments: number;
  sources: number;
  chunks: number;
  /** Indexed sources no memory file or transcript produces any more, removed. */
  sourcesRemoved: number;
  /** Vectors kept: same source, same chunk text; each keeps the model that made it. */
  chunkEmbeddingsKept: number;
  /** Chunks with no vector now: the next turn's update (or `mindstone memory backfill --embed`) embeds them. */
  chunksWithoutEmbedding: number;
};

/** Sources a rebuild indexes per transaction (#317 review): a gateway's write waits for one batch, not the whole rebuild. */
export const MEMORY_REBUILD_BATCH = 1000;

/**
 * Rebuilds the index from the permanent record (#317): memory files and transcripts, by the same
 * rules as the backfill (includeNonOwner, bookkeeping left out). The database is only an index.
 * - In batches (#317 review): sources nothing produces any more are removed first, then every source
 *   is indexed again, MEMORY_REBUILD_BATCH a transaction with a pause between them, so a running
 *   gateway's writes (a turn's update, a memory file it wrote) wait for one batch, never the whole
 *   rebuild. Each source changes in one transaction, so a reader meanwhile sees each source as it
 *   was or as it is now, never half of one, and never an empty index. Last, search rows and words
 *   left without a chunk are dropped. A new file swapped in would race the gateway's open
 *   connections and its WAL.
 * - A vector is kept when the same source has a chunk with the same text, with the model that made
 *   it (#140: another model's vector is never compared with this one's, and is embedded again by
 *   the paced re-embed). Nothing is sent to an embedder here: `embed` (the CLI's --embed) runs the
 *   backfill's embedding afterwards.
 * - Refused when the transcript folder is missing or empty while the index holds transcripts: that
 *   is an unmounted volume more often than a deleted history (#62).
 * - Interrupted, it leaves an index the next rebuild (or the next turn's update) completes.
 */
export async function rebuildSqliteMemoryIndex(options: { config?: MindStoneConfig; paths?: MindStoneRuntimePaths } = {}): Promise<SqliteMemoryRebuildResult> {
  const paths = options.paths ?? runtimePathsFromEnv();
  const databasePath = sqliteMemoryDatabasePath(paths);
  const { files, transcripts } = recordDocuments(paths, options.config);
  const documents = [...files, ...transcripts];
  const keep = new Set(documents.map((document) => document.id));
  const db = openDatabase(databasePath);
  const inBatch = (work: () => void) => {
    db.exec("BEGIN IMMEDIATE");
    try {
      work();
      db.exec("COMMIT");
    } catch (error) {
      if (db.isTransaction) db.exec("ROLLBACK");
      throw error;
    }
  };
  // A writer waiting on the lock (busy_timeout) gets in between batches. SQLite's busy handler
  // re-checks the lock on a back-off of up to 100 ms, so the gap must be longer than that or a
  // waiting write mostly misses it (#317 review round 2).
  const pause = () => new Promise<void>((resolve) => setTimeout(resolve, 250));
  try {
    initializeSchema(db, { reconcile: false });
    if (!transcriptDirUsable(paths)) {
      const held = db.prepare("SELECT count(*) AS n FROM memory_sources WHERE id LIKE 'transcript:%'").get() as { n: number };
      if (Number(held.n) > 0) {
        throw new Error(`the transcript folder is missing or has no transcripts, but the index holds ${held.n} transcript sources; nothing was changed (is a volume unmounted?)`);
      }
    }
    let sourcesRemoved = 0;
    let chunkEmbeddingsKept = 0;
    const stale = (db.prepare("SELECT id FROM memory_sources").all() as Array<{ id: string }>).map((row) => row.id).filter((id) => !keep.has(id));
    const deleteSource = db.prepare("DELETE FROM memory_sources WHERE id = ?");
    for (let offset = 0; offset < stale.length; offset += MEMORY_REBUILD_BATCH) {
      inBatch(() => {
        for (const id of stale.slice(offset, offset + MEMORY_REBUILD_BATCH)) sourcesRemoved += Number(deleteSource.run(id).changes);
      });
      await pause();
    }
    // A chunk whose source is gone (the foreign key cascades; this is for a store written without it).
    inBatch(() => db.exec("DELETE FROM memory_chunks WHERE source_id NOT IN (SELECT id FROM memory_sources)"));
    for (let offset = 0; offset < documents.length; offset += MEMORY_REBUILD_BATCH) {
      inBatch(() => {
        for (const document of documents.slice(offset, offset + MEMORY_REBUILD_BATCH)) chunkEmbeddingsKept += indexDocument(db, document).chunkEmbeddingsPreserved;
      });
      await pause();
    }
    // Search rows without a chunk, and words without a search row (a damaged index): dropped.
    inBatch(() => {
      db.exec("DELETE FROM memory_search WHERE chunk_id NOT IN (SELECT chunk_id FROM memory_chunks)");
      if (ftsAvailable(db)) db.exec("DELETE FROM memory_fts WHERE rowid IN (SELECT rowid FROM memory_fts WHERE rowid NOT IN (SELECT id FROM memory_search))");
    });
    const counts = db.prepare("SELECT (SELECT count(*) FROM memory_sources) AS sources, (SELECT count(*) FROM memory_chunks) AS chunks, (SELECT count(*) FROM memory_chunks WHERE embedding_json IS NULL) AS bare").get() as { sources: number; chunks: number; bare: number };
    return {
      databasePath,
      fileDocuments: files.length,
      transcriptDocuments: transcripts.length,
      sources: Number(counts.sources),
      chunks: Number(counts.chunks),
      sourcesRemoved,
      chunkEmbeddingsKept,
      chunksWithoutEmbedding: Number(counts.bare),
    };
  } finally {
    db.close();
  }
}

export type SqliteMemoryCoverageCount = { total: number; notIndexed: number; changed: number };

export type SqliteMemoryCoverage = {
  databasePath: string;
  present: boolean;
  /** Memory files (memory folder, MEMORY.md, journals, LOG.md): counts only, never names or text. */
  memoryFiles: SqliteMemoryCoverageCount;
  /** Transcript entries the index should hold (owner turns unless includeNonOwner), counts only. */
  transcripts: SqliteMemoryCoverageCount;
  /** Chunks the search index (#317) lacks, and search rows whose chunk is gone. */
  searchIndex: { chunks: number; missing: number; orphaned: number };
  error?: string;
};

/**
 * Whether every memory file and transcript is indexed (#317), for `mindstone doctor`: a source the
 * index doesn't hold (notIndexed) or holds with other text (changed), and chunks missing from the
 * search index. Counts per kind only: never a path, a name or any text of a private file. Read-only.
 */
export function sqliteMemoryIndexCoverage(options: { config?: MindStoneConfig; paths?: MindStoneRuntimePaths } = {}): SqliteMemoryCoverage {
  const paths = options.paths ?? runtimePathsFromEnv();
  const databasePath = sqliteMemoryDatabasePath(paths);
  const zero = (): SqliteMemoryCoverageCount => ({ total: 0, notIndexed: 0, changed: 0 });
  const result: SqliteMemoryCoverage = { databasePath, present: existsSync(databasePath), memoryFiles: zero(), transcripts: zero(), searchIndex: { chunks: 0, missing: 0, orphaned: 0 } };
  try {
    const { files, transcripts } = recordDocuments(paths, options.config);
    let indexed = new Map<string, string>();
    if (result.present) {
      const db = openDatabase(databasePath);
      try {
        initializeSchema(db, { reconcile: false });
        indexed = new Map((db.prepare("SELECT id, content_hash FROM memory_sources").all() as Array<{ id: string; content_hash: string }>).map((row) => [row.id, row.content_hash]));
        const search = db.prepare(`
          SELECT (SELECT count(*) FROM memory_chunks) AS chunks,
                 (SELECT count(*) FROM memory_chunks c WHERE NOT EXISTS (SELECT 1 FROM memory_search s WHERE s.chunk_id = c.chunk_id)) AS missing,
                 (SELECT count(*) FROM memory_search s WHERE NOT EXISTS (SELECT 1 FROM memory_chunks c WHERE c.chunk_id = s.chunk_id)) AS orphaned
        `).get() as { chunks: number; missing: number; orphaned: number };
        result.searchIndex = { chunks: Number(search.chunks), missing: Number(search.missing), orphaned: Number(search.orphaned) };
      } finally {
        db.close();
      }
    }
    const count = (documents: MemoryDocument[], into: SqliteMemoryCoverageCount) => {
      for (const document of documents) {
        into.total += 1;
        const hash = indexed.get(document.id);
        if (hash === undefined) into.notIndexed += 1;
        else if (hash !== hashText(document.text)) into.changed += 1;
      }
    };
    count(files, result.memoryFiles);
    count(transcripts, result.transcripts);
  } catch (error) {
    result.error = error instanceof Error ? error.message : String(error);
  }
  return result;
}

export type SqliteMemoryTurnIndexResult = {
  databasePath: string;
  sourcesIndexed: number;
  chunksEmbedded: number;
  /** The turn's own chunks the embedder refused on their own (#170). */
  chunksRejected: number;
};

/**
 * Keep the recall index current as the agent works (#106): called after each
 * reply, so a new chat can recall an earlier one without a manual backfill.
 * It indexes the one transcript file the turn was written to, and memory
 * files that are new or changed; a source whose text is unchanged is left as
 * it is. Chunks without an embedding are then embedded when a provider is
 * configured (otherwise recall uses the lexical fallback). The same audience
 * rule as the backfill applies: turns that weren't the owner's are left out
 * unless `memory.transcripts.includeNonOwner` is set.
 */
export type SqliteMemorySourcesIndexResult = { databasePath: string; sourcesIndexed: number; sourcesRemoved: number };

/**
 * The one entry point for indexing what was just written to memory (#317): memory files that are
 * new or changed (every one discovery finds; a source whose text is unchanged is left as it is) and,
 * given `transcriptFile`, that transcript's entries. Synchronous, words only: what it indexes is
 * found by word search as soon as it returns. Vectors follow from backfillSqliteMemoryEmbeddings
 * (the gateway queues it after the reply); chunks without one are found by their words meanwhile.
 * The gateway calls it after each turn and after it writes a memory file (an approved memory write,
 * the identity scaffold, USER.md); later lesson and journal writers call it the same way.
 */
export function indexSqliteMemorySources(options: {
  config?: MindStoneConfig;
  paths?: MindStoneRuntimePaths;
  transcriptFile?: string;
  /**
   * Memory files just removed from where discovery looks (a learned memory undone, #317 phase 2):
   * their sources leave the index in the same transaction, so recall stops finding them as this
   * returns. Only a path that no longer exists is removed, and never a transcript's source.
   */
  removedFiles?: string[];
  /** How long to wait for the lock (default 5 s); the gateway passes MEMORY_GATEWAY_BUSY_TIMEOUT_MS. */
  busyTimeoutMs?: number;
}): SqliteMemorySourcesIndexResult {
  const paths = options.paths ?? runtimePathsFromEnv();
  const databasePath = sqliteMemoryDatabasePath(paths);
  const documents = [
    ...discoverFileMemoryDocuments({ config: options.config, paths }),
    ...(options.transcriptFile === undefined
      ? []
      : transcriptDocuments(paths, {
          includeNonOwner: options.config?.memory?.transcripts?.includeNonOwner === true,
          config: options.config,
          onlyFile: basename(options.transcriptFile),
        })),
  ];
  const db = openDatabase(databasePath, { busyTimeoutMs: options.busyTimeoutMs });
  let sourcesIndexed = 0;
  let sourcesRemoved = 0;
  try {
    initializeSchema(db);
    const existingHash = db.prepare("SELECT content_hash FROM memory_sources WHERE id = ?");
    // IMMEDIATE: the write lock first, waited for (busy_timeout). A deferred transaction that reads and
    // then writes fails at once if another connection wrote in between (SQLITE_BUSY_SNAPSHOT, #317).
    db.exec("BEGIN IMMEDIATE");
    try {
      const gone = (options.removedFiles ?? []).map((file) => resolve(file)).filter((file) => !existsSync(file));
      if (gone.length > 0) {
        // By the id discovery gave it (learned: or memory: and its path from the data folder), and by
        // the path it was stored with, so a path written another way still finds it.
        const removedIds = db.prepare("SELECT id FROM memory_sources WHERE (id = ? OR id = ? OR path = ?) AND id NOT LIKE 'transcript:%'");
        const deleteChunks = db.prepare("DELETE FROM memory_chunks WHERE source_id = ?");
        const deleteSource = db.prepare("DELETE FROM memory_sources WHERE id = ?");
        for (const file of gone) {
          const fromData = relative(agentDataDir(paths), file);
          for (const row of removedIds.all(`learned:${fromData}`, `memory:${fromData}`, file) as Array<{ id: string }>) {
            deleteChunks.run(row.id);
            deleteSource.run(row.id);
            sourcesRemoved += 1;
          }
        }
      }
      for (const document of documents) {
        const row = existingHash.get(document.id) as { content_hash?: string } | undefined;
        if (row?.content_hash === hashText(document.text)) continue;
        indexDocument(db, document);
        sourcesIndexed += 1;
      }
      db.exec("COMMIT");
    } catch (error) {
      db.exec("ROLLBACK");
      throw error;
    }
  } finally {
    db.close();
  }
  return { databasePath, sourcesIndexed, sourcesRemoved };
}

export async function indexSqliteMemoryTurn(options: {
  /** The turn's transcript; without one, only memory files are indexed. */
  transcriptFile?: string;
  config?: MindStoneConfig;
  paths?: MindStoneRuntimePaths;
  provider?: MemoryEmbeddingProvider;
  /**
   * How many of another model's chunks to embed again after the turn's own
   * (default MEMORY_REEMBED_PER_TURN). The gateway passes 0 and paces them
   * with reembedSqliteMemoryOtherModel, off the update a turn waits for (#157).
   */
  otherModelLimit?: number;
  /** How long its writes wait for the lock (default 5 s); the gateway passes MEMORY_GATEWAY_BUSY_TIMEOUT_MS. */
  busyTimeoutMs?: number;
}): Promise<SqliteMemoryTurnIndexResult> {
  const paths = options.paths ?? runtimePathsFromEnv();
  const { databasePath, sourcesIndexed } = indexSqliteMemorySources({ config: options.config, paths, transcriptFile: options.transcriptFile, busyTimeoutMs: options.busyTimeoutMs });
  const provider = options.provider ?? createMemoryEmbeddingProvider(options.config);
  // The turn's own chunks, then (unless otherModelLimit is 0, as the gateway passes, #157) a few of
  // another model's: a model switch is finished over later turns (or at once by
  // `mindstone memory backfill --embed`), never ahead of this turn's chunks (#140 review).
  const embedded = provider
    ? await backfillSqliteMemoryEmbeddings({ paths, config: options.config, provider, newestFirst: true, otherModelLimit: options.otherModelLimit ?? MEMORY_REEMBED_PER_TURN, singlesPerRun: MEMORY_EMBED_SINGLES_PER_RUN, busyTimeoutMs: options.busyTimeoutMs })
    : undefined;
  return { databasePath, sourcesIndexed, chunksEmbedded: embedded?.chunksEmbedded ?? 0, chunksRejected: embedded?.chunksRejected ?? 0 };
}

/**
 * Embeds again up to `limit` (default MEMORY_REEMBED_PER_TURN) of the newest
 * chunks another model embedded, MEMORY_REEMBED_BATCH a request, awaiting
 * `beforeBatch` before each (#157): the gateway's paced share of a model
 * switch after a turn, which never holds up a turn's own chunks or its query.
 */
export async function reembedSqliteMemoryOtherModel(options: {
  config?: MindStoneConfig;
  paths?: MindStoneRuntimePaths;
  provider: MemoryEmbeddingProvider;
  limit?: number;
  beforeBatch?: () => Promise<void>;
  busyTimeoutMs?: number;
}): Promise<SqliteMemoryEmbeddingBackfillResult> {
  return backfillSqliteMemoryEmbeddings({
    paths: options.paths,
    config: options.config,
    provider: options.provider,
    otherModelOnly: true,
    otherModelLimit: options.limit ?? MEMORY_REEMBED_PER_TURN,
    batchSize: MEMORY_REEMBED_BATCH,
    beforeBatch: options.beforeBatch,
    singlesPerRun: MEMORY_EMBED_SINGLES_PER_RUN,
    busyTimeoutMs: options.busyTimeoutMs,
  });
}

export async function backfillSqliteMemoryEmbeddings(options: SqliteMemoryEmbeddingBackfillOptions = {}): Promise<SqliteMemoryEmbeddingBackfillResult> {
  const paths = options.paths ?? runtimePathsFromEnv();
  const databasePath = sqliteMemoryDatabasePath(paths);
  const provider = options.provider ?? createMemoryEmbeddingProvider(options.config);
  if (!provider) throw new Error("No memory embedding provider configured. Set memory.embeddingProvider, e.g. ollama:nomic-embed-text.");

  const spec = memoryEmbeddingSpec(provider);
  const db = openDatabase(databasePath, { busyTimeoutMs: options.busyTimeoutMs });
  initializeSchema(db);
  // A refusal whose chunk is gone (pruned, re-indexed under another id) or whose text changed is dropped, text and all (#170 review).
  try {
    dropStaleRejections(db);
  } catch (error) {
    db.close();
    throw error;
  }
  // A chunk this model refused before goes last, and one it refused MEMORY_EMBED_SKIP_AFTER times isn't
  // sent again while its text is the same (#170); --force sends everything.
  const order = `ORDER BY ${REFUSED_BEFORE} ASC, updated_at ${options.newestFirst ? "DESC" : "ASC"}, chunk_id ASC`;
  // Chunks with no vector, and chunks another model (or an unrecorded one) embedded (#140);
  // with otherModelLimit, every chunk with no vector first, then at most that many of the others, newest first.
  const rows = (options.force
    ? db.prepare(`SELECT chunk_id, text FROM memory_chunks ORDER BY updated_at ${options.newestFirst ? "DESC" : "ASC"}, chunk_id ASC`).all()
    : options.otherModelLimit === undefined
      ? db.prepare(`
        SELECT chunk_id, text
        FROM memory_chunks
        WHERE (embedding_json IS NULL OR embedding_spec IS NULL OR embedding_spec != ?) AND NOT ${heldBackForSpec()}
        ${order}
      `).all(spec, spec, spec)
      : [
          ...(options.otherModelOnly
            ? []
            : db.prepare(`SELECT chunk_id, text FROM memory_chunks WHERE embedding_json IS NULL AND NOT ${heldBackForSpec()} ${order}`).all(spec, spec)),
          ...db.prepare(`
            SELECT chunk_id, text
            FROM memory_chunks
            WHERE embedding_json IS NOT NULL AND (embedding_spec IS NULL OR embedding_spec != ?) AND NOT ${heldBackForSpec()}
            ORDER BY ${REFUSED_BEFORE} ASC, updated_at DESC, chunk_id ASC
            LIMIT ?
          `).all(spec, spec, spec, Math.max(0, Math.floor(options.otherModelLimit))),
        ]) as Array<{ chunk_id: string; text: string }>;

  const batchSize = Math.max(1, options.batchSize ?? 16);
  let chunksEmbedded = 0;
  let dimensions: number | undefined;
  // updated_at is left alone: an embedding isn't a change to the chunk, and recall ranks its window by
  // it, so re-embedding a whole index (after a model switch) must not turn old chats into new ones (#140 review).
  // Only the text that was embedded: a chunk re-indexed meanwhile keeps its own (#140 review).
  const update = db.prepare("UPDATE memory_chunks SET embedding_json = ?, embedding_spec = ? WHERE chunk_id = ? AND text = ?");
  // The search index's copy of the vector, as float32 (#317).
  const updateSearch = db.prepare("UPDATE memory_search SET embedding = ?, spec = ? WHERE chunk_id = ?");
  const still = db.prepare("SELECT 1 AS present FROM memory_chunks WHERE chunk_id = ? AND text = ?");
  const cleared = db.prepare("DELETE FROM memory_embed_rejections WHERE chunk_id = ? AND spec = ?");
  // One more refusal on its own, at most one per MEMORY_EMBED_REFUSAL_SPACING_MS (#170 review): an embedder
  // that refuses on and off can't skip a chunk in one burst of runs. The count starts again when the text
  // changes, and when a skip has run out (#170 review 3). A time ahead of now (a clock set back) is spaced out.
  const refused = db.prepare(`
    INSERT INTO memory_embed_rejections (chunk_id, spec, text, failures, reason, updated_at)
    VALUES ($chunk, $spec, $text, 1, $reason, $now)
    ON CONFLICT (chunk_id, spec) DO UPDATE SET
      failures = CASE
        WHEN memory_embed_rejections.text != excluded.text THEN 1
        WHEN memory_embed_rejections.updated_at > $now THEN memory_embed_rejections.failures + 1
        WHEN memory_embed_rejections.failures >= ${MEMORY_EMBED_SKIP_AFTER} AND memory_embed_rejections.updated_at <= $retry THEN 1
        WHEN memory_embed_rejections.updated_at <= $spaced THEN memory_embed_rejections.failures + 1
        ELSE memory_embed_rejections.failures
      END,
      updated_at = CASE
        WHEN memory_embed_rejections.text != excluded.text OR memory_embed_rejections.updated_at > $now OR memory_embed_rejections.updated_at <= $spaced THEN excluded.updated_at
        ELSE memory_embed_rejections.updated_at
      END,
      text = excluded.text,
      reason = excluded.reason
  `);
  let chunksRejected = 0;
  const record = (row: { chunk_id: string; text: string }, reasonError: unknown) => {
    // Only for the text that was refused: a chunk rewritten meanwhile keeps the record of its own (#170 review 3).
    if (still.get(row.chunk_id, row.text) === undefined) return;
    const now = Date.now();
    const reason = (reasonError instanceof Error ? reasonError.message : String(reasonError)).replace(/\p{C}/gu, " ").slice(0, 300);
    refused.run({
      $chunk: row.chunk_id,
      $spec: spec,
      $text: row.text,
      $reason: reason,
      $now: new Date(now).toISOString(),
      $spaced: new Date(now - MEMORY_EMBED_REFUSAL_SPACING_MS).toISOString(),
      $retry: new Date(now - MEMORY_EMBED_SKIP_RETRY_MS).toISOString(),
    });
    chunksRejected += 1;
  };

  /** Waits in beforeBatch, then leaves out a chunk removed or rewritten meanwhile (#157 review). */
  const ready = async (batch: Array<{ chunk_id: string; text: string }>) => {
    if (!options.beforeBatch) return batch;
    await options.beforeBatch();
    return batch.filter((row) => still.get(row.chunk_id, row.text) !== undefined);
  };
  const embedAndStore = async (batch: Array<{ chunk_id: string; text: string }>) => {
    const embeddings = await withUsagePurpose("memory_embed", () => provider.embedTexts(batch.map((row) => row.text)));
    if (embeddings.length !== batch.length) {
      throw new Error(`embedding provider returned ${embeddings.length} vectors for ${batch.length} chunks`);
    }
    try {
      db.exec("BEGIN");
      try {
        embeddings.forEach((embedding, index) => {
          dimensions ??= embedding.length;
          const changed = update.run(JSON.stringify(embedding), spec, batch[index].chunk_id, batch[index].text);
          if (Number(changed.changes) > 0) {
            chunksEmbedded += 1;
            const blob = vectorBlob(embedding.every((value) => Number.isFinite(value)) ? embedding : undefined);
            updateSearch.run(blob, blob ? spec : null, batch[index].chunk_id);
          }
          cleared.run(batch[index].chunk_id, spec);
        });
        db.exec("COMMIT");
      } catch (error) {
        if (db.isTransaction) db.exec("ROLLBACK");
        throw error;
      }
    } catch (error) {
      // The index couldn't be written (locked by another run, for one): not a refusal of the text (#170 review 2).
      throw Object.assign(new Error(`writing the memory index failed: ${error instanceof Error ? error.message : String(error)}`, { cause: error }), { storeFailed: true });
    }
  };
  /** The embedder refused the text: not an outage, and not a failure to write the index. */
  const refusal = (error: unknown) => !(error as { storeFailed?: boolean }).storeFailed && embeddingFailureCause(error) === "rejected";
  let singlesSent = 0;
  const refusedEverything = () =>
    Object.assign(
      new Error(`the embedding model ${spec} refused a request and then a short test text; check the model and its endpoint. Nothing from that request was counted as refused${chunksRejected > 0 ? ` (${chunksRejected} counted earlier in this run)` : ""}.`),
      { refusedEverything: true },
    );
  /**
   * After a request refused whole, and again after its single sends if none went in: one short text, to tell
   * texts this model can't take from an embedder that refuses everything (a chat model behind the embeddings route, a
   * proxy's 400 while its upstream is down) (#170 review). An outage here stops the run as anywhere.
   */
  const probeAccepted = async () => {
    await options.beforeBatch?.();
    try {
      await withUsagePurpose("embed_probe", () => provider.embedTexts([`${MEMORY_EMBED_PROBE_TEXT} ${randomUUID().slice(0, 8)}`]));
      return true;
    } catch (error) {
      if (embeddingFailureCause(error) !== "rejected") throw error;
      return false;
    }
  };

  try {
    for (let offset = 0; offset < rows.length; offset += batchSize) {
      const batch = await ready(rows.slice(offset, offset + batchSize));
      if (batch.length === 0) continue;
      try {
        await embedAndStore(batch);
      } catch (error) {
        // An embedder that is down or limiting requests stops the run as before; one that refused
        // the text gets the request's chunks one at a time, so a chunk it can't take (an old one
        // too long for a smaller model) doesn't stop the rest for good (#170).
        if (!refusal(error)) throw error;
        // This run has sent as many chunks alone as it may: it ends here, and the next run goes on.
        if (batch.length > 1 && options.singlesPerRun !== undefined && singlesSent + batch.length > options.singlesPerRun) break;
        // These texts, or everything? The short test text first (#170 review 3): an embedder that refuses
        // everything then costs this request and the test text, not a send of each chunk too.
        if (!(await probeAccepted())) throw refusedEverything();
        const refusedAlone: Array<{ row: { chunk_id: string; text: string }; error: unknown }> = [];
        let wentInAlone = false;
        if (batch.length === 1) {
          // A request of one chunk was that chunk alone already.
          refusedAlone.push({ row: batch[0]!, error });
        } else {
          singlesSent += batch.length;
          for (const row of batch) {
            const [single] = await ready([row]);
            if (!single) continue;
            try {
              await embedAndStore([single]);
              wentInAlone = true;
            } catch (alone) {
              if (!refusal(alone)) throw alone;
              refusedAlone.push({ row: single, error: alone });
            }
          }
        }
        if (refusedAlone.length === 0) continue;
        // Only a refusal shown to be about the text is counted: another chunk of the request went in
        // alone, or the test text went in. When none went in alone, the test text is sent again, so an
        // embedder that turned to refusing everything during the single sends counts nothing.
        if (!wentInAlone && batch.length > 1 && !(await probeAccepted())) throw refusedEverything();
        for (const { row, error: why } of refusedAlone) record(row, why);
      }
    }
  } finally {
    db.close();
  }

  return {
    databasePath,
    providerId: provider.id,
    model: provider.model,
    chunksConsidered: rows.length,
    chunksEmbedded,
    chunksRejected,
    dimensions,
  };
}

/**
 * One indexed source by its exact id, read only (experiential weighting, #188): its kind and stored metadata, never
 * its text. Undefined when the index is absent, can't be read, or holds no such source.
 */
export function lookupSqliteMemorySource(id: string, paths: MindStoneRuntimePaths = runtimePathsFromEnv()): { id: string; kind: string; metadata: Record<string, unknown> } | undefined {
  const databasePath = sqliteMemoryDatabasePath(paths);
  if (!existsSync(databasePath)) return undefined;
  let db: DatabaseSync | undefined;
  try {
    db = new DatabaseSync(databasePath, { readOnly: true });
    db.exec("PRAGMA busy_timeout = 2000");
    const row = db.prepare("SELECT id, kind, metadata_json FROM memory_sources WHERE id = ?").get(id) as { id: string; kind: string; metadata_json?: string | null } | undefined;
    if (!row) return undefined;
    let metadata: Record<string, unknown> = {};
    try {
      const parsed = row.metadata_json ? JSON.parse(row.metadata_json) : {};
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) metadata = parsed as Record<string, unknown>;
    } catch {
      // Unreadable metadata: treated as none.
    }
    return { id: row.id, kind: row.kind, metadata };
  } catch {
    return undefined;
  } finally {
    try { db?.close(); } catch { /* already closed */ }
  }
}

export function getSqliteMemoryIndexStats(paths: MindStoneRuntimePaths = runtimePathsFromEnv()): SqliteMemoryIndexStats {
  const databasePath = sqliteMemoryDatabasePath(paths);
  const sqliteVec = existsSync(databasePath) ? getSqliteVecStatus(paths) : { available: false, error: "database not present" };
  const empty = {
    databasePath,
    sources: 0,
    chunks: 0,
    embeddedChunks: 0,
    duplicateTextChunks: 0,
    vectorBackend: "lexical" as const,
    sqliteVec,
  };
  if (!existsSync(databasePath)) return { ...empty, present: false };
  try {
    const db = openDatabase(databasePath);
    initializeSchema(db);
    const counts = readIndexCounts(db, databasePath);
    const updated = db.prepare("SELECT max(updated_at) AS updatedAt FROM memory_chunks").get() as { updatedAt?: string };
    db.close();
    const embedded = counts.embeddedChunks;
    return {
      databasePath,
      present: true,
      ...counts,
      vectorBackend: sqliteVec.available ? "sqlite-vec" : embedded > 0 ? "js-cosine" : "lexical",
      sqliteVec,
      updatedAt: updated.updatedAt,
    };
  } catch (error) {
    return { ...empty, present: true, error: error instanceof Error ? error.message : String(error) };
  }
}

function staleSourceIds(db: DatabaseSync): string[] {
  const rows = db.prepare("SELECT id, path FROM memory_sources WHERE path IS NOT NULL").all() as Array<{ id: string; path?: string }>;
  return rows.filter((row) => row.path && !existsSync(row.path)).map((row) => row.id);
}

function duplicateTextChunkIds(db: DatabaseSync): string[] {
  const rows = db.prepare(`
    SELECT chunk_id, text, updated_at
    FROM memory_chunks
    ORDER BY updated_at DESC, chunk_id ASC
  `).all() as Array<{ chunk_id: string; text: string; updated_at: string }>;
  const seen = new Set<string>();
  const duplicates: string[] = [];
  for (const row of rows) {
    const key = hashText(row.text.trim());
    if (seen.has(key)) {
      duplicates.push(row.chunk_id);
      continue;
    }
    seen.add(key);
  }
  return duplicates;
}

function emptySourceIds(db: DatabaseSync): string[] {
  const rows = db.prepare("SELECT id FROM memory_sources WHERE id NOT IN (SELECT DISTINCT source_id FROM memory_chunks)").all() as Array<{ id: string }>;
  return rows.map((row) => row.id);
}

export function maintainSqliteMemoryIndex(options: SqliteMemoryMaintenanceOptions = {}): SqliteMemoryMaintenanceResult {
  const paths = options.paths ?? runtimePathsFromEnv();
  const databasePath = sqliteMemoryDatabasePath(paths);
  const dryRun = options.dryRun ?? false;
  const removeStaleSources = options.removeStaleSources ?? true;
  const deduplicateText = options.deduplicateText ?? false;
  const optimize = options.optimize ?? true;
  const vacuum = options.vacuum ?? true;
  if (!existsSync(databasePath)) {
    return {
      databasePath,
      present: false,
      dryRun,
      staleSourcesFound: 0,
      staleSourcesRemoved: 0,
      duplicateTextChunksFound: 0,
      duplicateTextChunksRemoved: 0,
      emptySourcesFound: 0,
      emptySourcesRemoved: 0,
      optimized: false,
      vacuumed: false,
    };
  }

  const db = openDatabase(databasePath);
  initializeSchema(db);
  try {
    const before = readIndexCounts(db, databasePath);
    const staleIds = removeStaleSources ? staleSourceIds(db) : [];
    const duplicateIds = deduplicateText ? duplicateTextChunkIds(db) : [];
    const emptyIdsBefore = emptySourceIds(db);
    let staleSourcesRemoved = 0;
    let duplicateTextChunksRemoved = 0;
    let emptySourcesRemoved = 0;

    if (!dryRun) {
      db.exec("BEGIN");
      try {
        const deleteSource = db.prepare("DELETE FROM memory_sources WHERE id = ?");
        for (const id of staleIds) {
          const result = deleteSource.run(id);
          staleSourcesRemoved += Number(result.changes ?? 0);
        }
        const deleteChunk = db.prepare("DELETE FROM memory_chunks WHERE chunk_id = ?");
        for (const id of duplicateIds) {
          const result = deleteChunk.run(id);
          duplicateTextChunksRemoved += Number(result.changes ?? 0);
        }
        const emptyResult = db.prepare("DELETE FROM memory_sources WHERE id NOT IN (SELECT DISTINCT source_id FROM memory_chunks)").run();
        emptySourcesRemoved = Number(emptyResult.changes ?? 0);
        // A refusal record whose chunk is gone or whose text changed is dropped, text and all (#170 review).
        dropStaleRejections(db);
        db.exec("COMMIT");
      } catch (error) {
        db.exec("ROLLBACK");
        throw error;
      }
    }

    let optimized = false;
    let vacuumed = false;
    // The word index keeps a deleted chunk's words in its segments until they are merged (#317 review):
    // FTS5's optimize merges them away, so the words of deleted memory don't stay in the file. Before VACUUM.
    if (!dryRun && (optimize || vacuum) && ftsAvailable(db)) db.exec("INSERT INTO memory_fts (memory_fts) VALUES ('optimize')");
    if (!dryRun && optimize) {
      db.exec("PRAGMA optimize");
      db.exec("REINDEX");
      optimized = true;
    }
    if (!dryRun && vacuum) {
      db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
      db.exec("VACUUM");
      vacuumed = true;
    }
    const after = readIndexCounts(db, databasePath);
    return {
      databasePath,
      present: true,
      dryRun,
      staleSourcesFound: staleIds.length,
      staleSourcesRemoved,
      duplicateTextChunksFound: duplicateIds.length,
      duplicateTextChunksRemoved,
      emptySourcesFound: emptyIdsBefore.length,
      emptySourcesRemoved,
      optimized,
      vacuumed,
      before,
      after,
    };
  } catch (error) {
    return {
      databasePath,
      present: true,
      dryRun,
      staleSourcesFound: 0,
      staleSourcesRemoved: 0,
      duplicateTextChunksFound: 0,
      duplicateTextChunksRemoved: 0,
      emptySourcesFound: 0,
      emptySourcesRemoved: 0,
      optimized: false,
      vacuumed: false,
      error: error instanceof Error ? error.message : String(error),
    };
  } finally {
    db.close();
  }
}

/**
 * An app, tenant or user scope. An agentId alone is the owner's own App Engine
 * run, which recalls the owner's chats (#106 review); a tenant's run carries
 * excludeOwnerTranscripts whatever its scope holds.
 */
function isScopedQuery(scope: Record<string, string> | undefined): boolean {
  return Boolean(scope && (["appId", "tenantId", "userId"] as const).some((dim) => typeof scope[dim] === "string" && scope[dim] !== ""));
}

/** The owner's unscoped chat transcripts (and what was learned from them) stay out of this query: a scoped query, or one that says so. */
function excludesOwnerTranscripts(query: MemoryQuery): boolean {
  return query.excludeOwnerTranscripts === true || isScopedQuery(query.scope);
}

/** An index row in the shape the dating rule reads. */
function datableRow(row: StoredChunk): MemoryDatable {
  return { kind: row.kind, path: row.path, metadata: { sourceTimestamp: row.source_timestamp ?? undefined } };
}

/**
 * The WHERE clauses every search applies over memory_search (alias s) before ranking (#62, #120, #317).
 * part "dated": rows with a stored date, inside the search's date bounds; "undated": rows without one
 * (dated afterwards by record-date.ts). No part: no date clause.
 */
function searchFilters(query: MemoryQuery, part?: "dated" | "undated"): { where: string[]; params: SQLInputValue[] } {
  const where: string[] = [];
  const params: SQLInputValue[] = [];
  for (const dim of RECALL_SCOPE_DIMENSIONS) {
    where.push(`(json_extract(s.scope_json, '$.${dim}') IS NULL OR json_extract(s.scope_json, '$.${dim}') = ?)`);
    params.push(query.scope?.[dim] ?? null);
  }
  // A scoped query (a tenant's App Engine run) never gets the owner's unscoped chat transcripts (#106 review, pending #71).
  // A learned memory (#317 phase 2) is what the owner's chats said: it follows their rule.
  if (excludesOwnerTranscripts(query)) where.push("NOT ((s.source_id LIKE 'transcript:%' OR s.source_id LIKE 'learned:%') AND s.scope_json IS NULL)");
  const search = query.search;
  if (search?.kinds) {
    where.push(`s.kind IN (${search.kinds.map(() => "?").join(", ")})`);
    params.push(...search.kinds);
  }
  if (part === "undated") where.push("s.source_ts IS NULL");
  if (part === "dated") {
    where.push("s.source_ts IS NOT NULL");
    if (search?.since) {
      where.push("julianday(s.source_ts) >= julianday(?)");
      params.push(search.since);
    }
    if (search?.until) {
      where.push("julianday(s.source_ts) < julianday(?)");
      params.push(search.until);
    }
  }
  return { where, params };
}

/** The chunks for these search ids (any order). The source's stored date is selected only for a memory search tool query (#120). */
function fetchChunks(db: DatabaseSync, ids: number[], withSourceTimestamp: boolean): StoredChunk[] {
  const rows: StoredChunk[] = [];
  const unique = [...new Set(ids)];
  for (let offset = 0; offset < unique.length; offset += 500) {
    const batch = unique.slice(offset, offset + 500);
    rows.push(...(db.prepare(`
      SELECT c.chunk_id, c.source_id, c.kind, c.path, c.title, c.ordinal, c.text, c.token_estimate, c.embedding_json, c.metadata_json${withSourceTimestamp ? ", s.source_ts AS source_timestamp" : ""}
      FROM memory_search s JOIN memory_chunks c ON c.chunk_id = s.chunk_id
      WHERE s.id IN (${batch.map(() => "?").join(", ")})
    `).all(...batch) as StoredChunk[]));
  }
  return rows;
}

function validJson(value: string | null | undefined): boolean {
  if (value === null || value === undefined) return true;
  try {
    JSON.parse(value);
    return true;
  } catch {
    return false;
  }
}

/** The `take` nearest rows by cosine similarity, in JS: the path without sqlite-vec (#317). */
function nearestInJs(rows: Iterable<{ id: number; embedding: Uint8Array }>, query: Float32Array, take: number | undefined): number[] {
  let queryNorm = 0;
  for (let index = 0; index < query.length; index += 1) queryNorm += query[index]! * query[index]!;
  queryNorm = Math.sqrt(queryNorm);
  const scored: Array<{ id: number; score: number }> = [];
  for (const row of rows) {
    const vector = blobVector(row.embedding);
    if (!vector || vector.length !== query.length || queryNorm === 0) continue;
    let dot = 0;
    let norm = 0;
    for (let index = 0; index < vector.length; index += 1) {
      dot += query[index]! * vector[index]!;
      norm += vector[index]! * vector[index]!;
    }
    if (norm === 0) continue;
    scored.push({ id: Number(row.id), score: dot / (queryNorm * Math.sqrt(norm)) });
  }
  scored.sort((a, b) => b.score - a.score || a.id - b.id);
  return (take === undefined ? scored : scored.slice(0, take)).map((entry) => entry.id);
}

export class SqliteMemoryRecallProvider implements MemoryRecallProvider {
  readonly id = "sqlite";
  readonly #databasePath: string;
  readonly #embeddingProvider?: MemoryEmbeddingProvider;

  constructor(options: { databasePath?: string; embeddingProvider?: MemoryEmbeddingProvider } = {}) {
    this.#databasePath = options.databasePath ?? sqliteMemoryDatabasePath();
    this.#embeddingProvider = options.embeddingProvider;
  }

  /**
   * Never throws (#317 review): a store that can't be read, a query SQLite refuses, anything, is
   * logged and answered with no hits, so auto-recall degrades and the turn goes on, and the search
   * tool says it found nothing rather than failing the turn.
   */
  async search(query: MemoryQuery): Promise<MemoryHit[]> {
    try {
      return await this.#search(query);
    } catch (error) {
      console.warn(`[mindstone] memory search failed; answering with no memory hits: ${error instanceof Error ? error.message : String(error)}`);
      return [];
    }
  }

  async #search(query: MemoryQuery): Promise<MemoryHit[]> {
    if (!existsSync(this.#databasePath)) return [];
    // The memory search tool's kinds (#120): none matches nothing.
    if (query.search?.kinds && query.search.kinds.length === 0) return [];
    // The memory search tool with no query text (#120): every chunk that passes its filters, newest first.
    if (query.search?.browse) return this.#browse(query);
    if (this.#embeddingProvider) {
      try {
        const embeddingHits = await this.#embeddingSearch(query);
        if (embeddingHits.length > 0) {
          // Chunks not embedded yet (the latest turn while the embedder was
          // slow or down) are still found by their words (#106 review).
          const pending = this.#lexicalSearch(query, true);
          const limit = query.limit ?? 8;
          return [...embeddingHits, ...pending]
            .sort((a, b) => b.score - a.score || a.chunkId.localeCompare(b.chunkId))
            .slice(0, limit);
        }
      } catch {
        // Fall through to lexical scoring. AutoRecall should degrade, not break chat routing, when an embedder is down.
      }
    }
    return this.#lexicalSearch(query);
  }

  /**
   * Candidate chunks from the search index over every row (#317; it replaced the newest-5,000-row
   * window of #106). `rank` is one ranked query over memory_search (alias s) given the filters'
   * WHERE clauses: it returns chunk ids (memory_search.id) best first, at most `take` when given.
   * The filters run before ranking, as the window's did (#62): scope (each scope dimension a chunk
   * carries must equal the query's), a scoped query never gets the owner's unscoped transcripts,
   * the search tool's kinds and the source's stored date. A source with no stored date (a memory
   * file, a journal: few) is dated by the one rule the tool shows (record-date.ts): those rows are
   * ranked apart, all of them, and dated here, so a row the rule puts out of range takes no slot.
   * #inScope checks the rows again (it treats non-string values as absent, so the SQL is the
   * stricter of the two).
   */
  #candidates(db: DatabaseSync, query: MemoryQuery, take: number | undefined, rank: (where: string[], params: SQLInputValue[], take: number | undefined) => number[]): StoredChunk[] {
    const search = query.search;
    const dated = Boolean(search?.since || search?.until);
    const parts: Array<{ part?: "dated" | "undated"; take?: number }> = dated || search?.browse
      ? [{ part: "dated", take }, { part: "undated" }]
      : [{ take }];
    const ids = parts.flatMap(({ part, take: partTake }) => {
      const { where, params } = searchFilters(query, part);
      return rank(where, params, partTake);
    });
    const rows = fetchChunks(db, ids, Boolean(search));
    const inRange = dated
      ? (row: StoredChunk) => row.source_timestamp != null || memoryRecordInRange(datableRow(row), { since: search!.since, until: search!.until, timeZone: search!.timeZone ?? "UTC" })
      : () => true;
    // A row whose metadata isn't valid JSON is left out, as the window's SQL left it out (json_valid).
    return rows.filter((row) => validJson(row.metadata_json) && inRange(row) && this.#inScope(row, query));
  }

  /**
   * Scope is applied before ranking (#62): a scoped chunk is only a candidate
   * for a query at its exact scope, so one tenant's volume can't crowd
   * everyone else out of the top results. No query scope (the owner's own
   * recall) means no scoped chunk is a candidate.
   */
  #inScope(row: StoredChunk, query: MemoryQuery): boolean {
    if (!row.metadata_json || !row.metadata_json.includes('"scope"')) return !(excludesOwnerTranscripts(query) && (row.source_id.startsWith("transcript:") || isLearnedMemoryId(row.source_id)));
    try {
      const metadata = JSON.parse(row.metadata_json) as Record<string, unknown>;
      return scopeMatchesRecallFilter(metadata.scope as Record<string, unknown> | undefined, query.scope);
    } catch {
      return false;
    }
  }

  /**
   * By meaning: the nearest chunks with a vector from this model, over every row that passes the
   * filters. With sqlite-vec loaded the distance runs in SQLite (vec_distance_cosine on the float32
   * copy); without it, in JS over the same copy. A few more than `limit` are taken, then scored
   * from the stored vector exactly as before (cosineSimilarity), so scores don't change.
   */
  async #embeddingSearch(query: MemoryQuery): Promise<MemoryHit[]> {
    if (!this.#embeddingProvider) return [];
    const provider = this.#embeddingProvider;
    const [queryEmbedding] = await withUsagePurpose("memory_recall", () => provider.embedTexts([query.text]));
    if (!queryEmbedding) return [];
    const limit = query.limit ?? 8;
    const spec = memoryEmbeddingSpec(this.#embeddingProvider);
    const queryBlob = vectorBlob(queryEmbedding);
    const queryVector = blobVector(queryBlob);
    if (!queryBlob || !queryVector) return [];
    const db = openDatabase(this.#databasePath);
    try {
      initializeSchema(db);
      const rows = this.#candidates(db, query, limit + 8, (where, params, take) => {
        const clauses = ["s.embedding IS NOT NULL", "s.spec = ?", ...where];
        const values = [spec, ...params];
        if (sqliteVecOn(db)) {
          try {
            return (db.prepare(`
              SELECT s.id AS id FROM memory_search s WHERE ${clauses.join(" AND ")}
              ORDER BY vec_distance_cosine(s.embedding, ?) ASC, s.chunk_id ${take === undefined ? "" : "LIMIT ?"}
            `).all(...values, queryBlob, ...(take === undefined ? [] : [take])) as Array<{ id: number }>).map((row) => Number(row.id));
          } catch {
            // A vector of another size under this model name, or a zero vector: compared in JS below.
          }
        }
        return nearestInJs(db.prepare(`SELECT s.id AS id, s.embedding AS embedding FROM memory_search s WHERE ${clauses.join(" AND ")}`).iterate(...values) as Iterable<{ id: number; embedding: Uint8Array }>, queryVector, take);
      });
      return rows
        .map((row) => {
          const embedding = parseEmbedding(row.embedding_json);
          const score = embedding ? cosineSimilarity(queryEmbedding, embedding) : 0;
          return this.#hitFromRow(row, score, "embedding");
        })
        .filter((hit) => hit.score > 0)
        .sort((a, b) => b.score - a.score || a.chunkId.localeCompare(b.chunkId))
        .slice(0, limit);
    } finally {
      db.close();
    }
  }

  /**
   * By words: lexicalScore (the share of the query's words a chunk holds), over every row that
   * passes the filters. FTS5 finds the chunks holding any of the words and counts how many each
   * holds, which orders them as lexicalScore does, so only the best `limit` are read and scored.
   * A query of more than MEMORY_FTS_MAX_WORDS distinct words (a pasted document) sends only its first
   * MEMORY_FTS_MAX_WORDS to FTS5, one MATCH each in one compound SELECT, which SQLite caps at 500
   * terms (#317 review); four times as many candidates are read then, and every one is still scored
   * on all of the query's words.
   * pendingOnly: chunks without a vector from this model (not embedded yet, or by another model, #140).
   */
  #lexicalSearch(query: MemoryQuery, pendingOnly = false): MemoryHit[] {
    const limit = query.limit ?? 8;
    const allWords = [...words(query.text)];
    if (allWords.length === 0) return [];
    const queryWords = allWords.slice(0, MEMORY_FTS_MAX_WORDS);
    const widen = queryWords.length < allWords.length ? 4 : 1;
    const spec = this.#embeddingProvider ? memoryEmbeddingSpec(this.#embeddingProvider) : "";
    const db = openDatabase(this.#databasePath);
    try {
      initializeSchema(db);
      const fts = ftsSearchOn(db);
      const rows = this.#candidates(db, query, limit * widen, (where, params, take) => {
        const clauses = [...(pendingOnly ? ["(s.embedding IS NULL OR s.spec IS NULL OR s.spec != ?)"] : []), ...where];
        const values = [...(pendingOnly ? [spec] : []), ...params];
        // Without FTS5, every row that passes the filters is read and scored (no window: slower, same results).
        if (!fts) return (db.prepare(`SELECT s.id AS id FROM memory_search s WHERE ${clauses.join(" AND ")}`).all(...values) as Array<{ id: number }>).map((row) => Number(row.id));
        const matches = queryWords.map(() => "SELECT rowid AS rid FROM memory_fts WHERE memory_fts MATCH ?").join(" UNION ALL ");
        return (db.prepare(`
          SELECT s.id AS id FROM (SELECT rid, count(*) AS n FROM (${matches}) GROUP BY rid) m
          JOIN memory_search s ON s.id = m.rid
          WHERE ${clauses.join(" AND ")}
          ORDER BY m.n DESC, s.chunk_id ${take === undefined ? "" : "LIMIT ?"}
        `).all(...queryWords.map((word) => `"${word}"`), ...values, ...(take === undefined ? [] : [take])) as Array<{ id: number }>).map((row) => Number(row.id));
      });
      return rows
        .map((row) => this.#hitFromRow(row, lexicalScore(query.text, row.text), "lexical"))
        .filter((hit) => hit.score > 0)
        .sort((a, b) => b.score - a.score || a.chunkId.localeCompare(b.chunkId))
        .slice(0, limit);
    } finally {
      db.close();
    }
  }

  /** Every chunk that passes the search tool's filters, newest stored date first (#120), over every row (#317). */
  #browse(query: MemoryQuery): MemoryHit[] {
    const limit = query.limit ?? 8;
    // Sorted by the date the tool shows (record-date.ts), so an undated journal or memory file isn't cut as the oldest.
    const timeZone = query.search?.timeZone ?? "UTC";
    const at = (hit: MemoryHit) => memoryRecordDateMs(hit, timeZone);
    const db = openDatabase(this.#databasePath);
    try {
      initializeSchema(db);
      const rows = this.#candidates(db, { ...query, search: query.search ?? { browse: true } }, limit, (where, params, take) =>
        (db.prepare(`
          SELECT s.id AS id FROM memory_search s WHERE ${where.join(" AND ")}
          ORDER BY julianday(s.source_ts) DESC, s.chunk_id ${take === undefined ? "" : "LIMIT ?"}
        `).all(...params, ...(take === undefined ? [] : [take])) as Array<{ id: number }>).map((row) => Number(row.id)));
      return rows
        .map((row) => this.#hitFromRow(row, 1, "browse"))
        .sort((a, b) => at(b) - at(a) || a.chunkId.localeCompare(b.chunkId))
        .slice(0, limit);
    } finally {
      db.close();
    }
  }

  #hitFromRow(row: StoredChunk, score: number, recallMode: "embedding" | "lexical" | "browse"): MemoryHit {
    const metadata = row.metadata_json ? JSON.parse(row.metadata_json) as Record<string, unknown> : undefined;
    // Only a memory search tool query selects the source's date (#120). It goes in the metadata, not in
    // `timestamp`, which SCRI ranking reads for recency: auto-recall's ranking is unchanged.
    const searchFields = row.source_timestamp !== undefined
      ? { sourceTimestamp: row.source_timestamp ?? undefined }
      : {};
    return {
      id: row.source_id,
      chunkId: row.chunk_id,
      sourceId: row.source_id,
      kind: row.kind as MemoryHit["kind"],
      path: row.path,
      title: row.title,
      ordinal: row.ordinal,
      text: row.text,
      metadata: { ...(metadata ?? {}), tokenEstimate: row.token_estimate, recallMode, ...searchFields },
      score,
      distance: recallMode === "embedding" ? 1 - score : undefined,
    };
  }
}

export function createSqliteMemoryRecallProvider(options: {
  config?: MindStoneConfig;
  paths?: MindStoneRuntimePaths;
  /** The turn's shared embedder (#125 §5); by default one is made from the config. */
  embeddingProvider?: MemoryEmbeddingProvider;
} = {}): MemoryRecallProvider | undefined {
  const paths = options.paths ?? runtimePathsFromEnv();
  const databasePath = sqliteMemoryDatabasePath(paths);
  return existsSync(databasePath)
    ? new SqliteMemoryRecallProvider({ databasePath, embeddingProvider: options.embeddingProvider ?? createMemoryEmbeddingProvider(options.config) })
    : undefined;
}
