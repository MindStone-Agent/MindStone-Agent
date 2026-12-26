import { existsSync, lstatSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join, relative, resolve, sep } from "node:path";
import type { MindStoneConfig } from "../config/types.js";
import { memoryEmbeddingSpec, type MemoryEmbeddingProvider } from "../memory/embedding.js";
import type { MemoryDocument } from "../memory/types.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import type {
  MindStoneKbIndex,
  MindStoneKbIndexEntry,
  MindStoneKbIndexPartial,
  MindStoneKbSearchHit,
  MindStoneKbSourceStatus,
  MindStoneKbStatus,
  MindStoneKbVectorsStatus,
  MindStoneKnowledgebase,
  MindStoneKnowledgebaseCatalog,
  MindStoneKnowledgebaseSummary,
} from "./types.js";
import { knowledgebasesMadeForStore, madeByKnowledgebasesForTurn, madeByUserAgentKnowledgebaseTargets, userAgentKnowledgebaseTargets, type TurnKnowledgebases, type UserAgentKnowledgebaseTarget } from "./turn.js";
import { KB_CHUNK_LIMITS, splitDocumentIntoParts, type KbDocumentPart } from "./chunks.js";
import { uploadedDocumentHeader } from "./documents.js";
import { questionWords, wordMatchScore } from "./words.js";
import {
  loadFolderSourceDocuments,
  loadUrlSourceDocument,
  parseExternalSources,
  type ExternalSourceDocument,
} from "./sources.js";
import {
  KB_REEMBED_MAX_FAILURES,
  KB_REEMBED_NOTE,
  KB_REEMBED_STATE_FALLBACK,
  KB_REEMBED_STATE_FILE,
  KB_VECTORS_FILE,
  clearKbReembedState,
  kbVectorsStatus,
  readKbReembedState,
  readKbVectors,
  removeKbVectors,
  writeKbReembedState,
  writeKbVectors,
  type KbReembedState,
  type KbVectorsWriteResult,
} from "./vectors.js";

/**
 * Knowledgebase v1 layout (issue #13):
 *
 *   <kbDir>/<id>/kb.json       — catalog metadata
 *   <kbDir>/<id>/sources/*.md  — source documents (markdown, nested dirs allowed)
 *   <kbDir>/<id>/index.json    — generated index; ingest is deterministic (extractive), never model-driven
 *   <kbDir>/<id>/vectors.json  — generated: each entry embedded with the install's embedder (#125 §5)
 */

const DEFAULT_SUMMARY_CHARS = 400;

export function knowledgebasesDirFromConfig(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): string {
  const resolved = paths ?? runtimePathsFromEnv();
  return resolve(config?.knowledgebases?.dir ?? join(resolved.dataDir, "knowledgebases"));
}

export type LoadKnowledgebaseResult =
  | { ok: true; kb: MindStoneKnowledgebase }
  | { ok: false; kbId: string; error: string };

export function loadMindStoneKnowledgebase(kbDir: string, kbId: string): LoadKnowledgebaseResult {
  const dir = join(kbDir, kbId);
  const catalogPath = join(dir, "kb.json");
  if (!existsSync(catalogPath)) {
    return { ok: false, kbId, error: `kb.json not found at ${catalogPath}` };
  }
  let catalog: MindStoneKnowledgebaseCatalog = {};
  try {
    const parsed = JSON.parse(readFileSync(catalogPath, "utf-8"));
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      const record = parsed as Record<string, unknown>;
      catalog = {
        name: typeof record.name === "string" ? record.name : undefined,
        version: typeof record.version === "string" ? record.version : undefined,
        description: typeof record.description === "string" ? record.description : undefined,
        externalSources: record.externalSources,
      };
    }
  } catch (error) {
    return { ok: false, kbId, error: `kb.json is not valid JSON: ${error instanceof Error ? error.message : String(error)}` };
  }
  return {
    ok: true,
    kb: {
      id: kbId,
      dir,
      name: catalog.name ?? kbId,
      version: catalog.version,
      description: catalog.description,
      sourcesDir: join(dir, "sources"),
      indexPath: join(dir, "index.json"),
      externalSources: parseExternalSources(catalog.externalSources),
    },
  };
}

function walkMarkdownFiles(dir: string, noLinks = false): string[] {
  if (!existsSync(dir) || !statSync(dir).isDirectory()) return [];
  const output: string[] = [];
  for (const name of readdirSync(dir).sort()) {
    if (name.startsWith(".")) continue;
    const path = join(dir, name);
    if (noLinks && lstatSync(path).isSymbolicLink()) throw new Error(`${path} is a link; a persona's knowledge base must be its own files`);
    const stats = statSync(path);
    if (stats.isDirectory()) {
      output.push(...walkMarkdownFiles(path, noLinks));
      continue;
    }
    if (stats.isFile() && name.toLowerCase().endsWith(".md")) output.push(path);
  }
  return output;
}

type ParsedSource = {
  title?: string;
  sections: Array<{ heading?: string; text: string }>;
};

function parseSourceMarkdown(raw: string): ParsedSource {
  const normalized = raw.replace(/\r\n/g, "\n");
  let body = normalized;
  if (body.startsWith("---\n")) {
    const end = body.indexOf("\n---", 4);
    if (end !== -1) body = body.slice(end + "\n---".length);
  }
  body = body.trim();

  const lines = body.split("\n");
  let title: string | undefined;
  const sections: Array<{ heading?: string; text: string }> = [];
  let current: { heading?: string; buffer: string[] } = { buffer: [] };

  const flush = () => {
    const text = current.buffer.join("\n").trim();
    if (text || current.heading) sections.push({ heading: current.heading, text });
  };

  for (const line of lines) {
    const h1 = /^#\s+(.+)$/.exec(line.trim());
    if (h1 && title === undefined) {
      title = h1[1].trim();
      continue;
    }
    const h2 = /^##\s+(.+)$/.exec(line.trim());
    if (h2) {
      flush();
      current = { heading: h2[1].trim(), buffer: [] };
      continue;
    }
    current.buffer.push(line);
  }
  flush();

  if (sections.length === 0) sections.push({ text: "" });
  return { title, sections };
}

function extractSummary(text: string, maxChars: number): string {
  const paragraph = text
    .split(/\n\s*\n/)
    .map((block) => block.replace(/\s+/g, " ").trim())
    .find((block) => block.length > 0);
  const summary = paragraph ?? "";
  return summary.length > maxChars ? `${summary.slice(0, maxChars - 1).trimEnd()}…` : summary;
}

function sectionSlug(heading: string | undefined, ordinal: number): string {
  if (!heading) return String(ordinal);
  return heading
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "") || String(ordinal);
}

/**
 * Why a persona's private KB can't be used as its own files (#125): its
 * folder, kb.json, index.json, vectors.json or sources folder is a link. Undefined when none is. Missing
 * files aren't an error here; the loader reports those.
 */
export function privateKnowledgebaseLinkError(kbDir: string, kbId: string): string | undefined {
  for (const path of [join(kbDir, kbId), join(kbDir, kbId, "kb.json"), join(kbDir, kbId, "index.json"), join(kbDir, kbId, KB_VECTORS_FILE), join(kbDir, kbId, KB_REEMBED_STATE_FILE), join(kbDir, kbId, "sources")]) {
    try {
      if (lstatSync(path).isSymbolicLink()) return `${relative(kbDir, path)} is a link; a persona's knowledge base must be its own files`;
    } catch {
      // not there
    }
  }
  return undefined;
}

/**
 * A workflow step's KB ids that match no KB in any of these folders (#125).
 * They narrow nothing, so the turn records them for the step's author.
 */
export function unknownKnowledgebaseIds(ids: string[] | undefined, kbDirs: Array<string | undefined>): string[] {
  if (!ids?.length) return [];
  const known = new Set(kbDirs.flatMap((dir) => (dir ? discoverMindStoneKnowledgebases(dir).map((summary) => summary.id) : [])));
  return ids.filter((id) => !known.has(id));
}

export type IngestKnowledgebaseResult =
  | {
    ok: true;
    kbId: string;
    indexPath: string;
    entryCount: number;
    sourceCount: number;
    vectors: KbVectorsWriteResult;
    /** Uploaded documents the index does not hold whole, when the KB is past its limit of entries (#279). */
    partial?: MindStoneKbIndexPartial;
  }
  | { ok: false; kbId: string; error: string };

function entriesFromParsedSource(params: {
  sourcePath: string;
  parsed: ParsedSource;
  titleHint?: string;
  citationBase: string;
  displayName?: string;
  mtimeMs: number;
  maxSummaryChars: number;
  origin?: string;
  sensitivity?: string;
  fetchedAt?: string;
}): MindStoneKbIndexEntry[] {
  const entries: MindStoneKbIndexEntry[] = [];
  const title = params.parsed.title ?? params.titleHint;
  params.parsed.sections.forEach((section, ordinal) => {
    if (!section.text.trim()) return;
    const slug = sectionSlug(section.heading, ordinal);
    entries.push({
      entryId: `${params.sourcePath}#${slug}`,
      sourceId: params.sourcePath,
      sourcePath: params.sourcePath,
      sourceTitle: title,
      ...(params.displayName ? { displayName: params.displayName } : {}),
      section: section.heading,
      citation: section.heading ? `${params.citationBase} § ${section.heading}` : params.citationBase,
      summary: extractSummary(section.text, params.maxSummaryChars),
      text: section.text,
      sourceMtimeMs: params.mtimeMs,
      origin: params.origin,
      sensitivity: params.sensitivity,
      fetchedAt: params.fetchedAt,
    });
  });
  return entries;
}

/**
 * The index entries of an uploaded document (#279): its first `take` parts.
 * Each holds its passage whole, cites the document by its title with the
 * nearest heading and its place ("part 3 of 12", left out for a document of
 * one part), and is embedded whole.
 */
function entriesFromDocumentParts(params: {
  sourcePath: string;
  title: string;
  parts: KbDocumentPart[];
  take: number;
  mtimeMs: number;
  maxSummaryChars: number;
}): MindStoneKbIndexEntry[] {
  const total = params.parts.length;
  return params.parts.slice(0, params.take).map((part, ordinal) => ({
    entryId: `${params.sourcePath}#part-${ordinal + 1}`,
    sourceId: params.sourcePath,
    sourcePath: params.sourcePath,
    sourceTitle: params.title,
    displayName: params.title,
    part: ordinal + 1,
    parts: total,
    ...(part.heading ? { section: part.heading } : {}),
    citation: `${params.title}${part.heading ? ` § ${part.heading}` : ""}${total > 1 ? ` (part ${ordinal + 1} of ${total})` : ""}`,
    summary: extractSummary(part.text, params.maxSummaryChars),
    text: part.text,
    sourceMtimeMs: params.mtimeMs,
  }));
}

/** Lets the event loop run other work: indexing a large KB is done in steps (#279). */
function yieldToEventLoop(): Promise<void> {
  return new Promise<void>((resolve) => setImmediate(resolve));
}

/**
 * Deterministic extractive ingest: walk sources/, pull declared external
 * sources (folders at their real paths; URLs fetched HERE and only here —
 * issue #23), split on H2 sections, preserve citations. No model calls.
 * A failing external source fails the ingest LOUDLY rather than silently
 * indexing a partial KB.
 */
export async function ingestMindStoneKnowledgebase(
  kbDir: string,
  kbId: string,
  options: {
    now?: string;
    maxSummaryChars?: number;
    noLinks?: boolean;
    fetchTimeoutMs?: number;
    maxFetchBytes?: number;
    /**
     * A persona's private KB (#125): its URLs are fetched with the host checks
     * of `loadUrlSourceDocument`'s `privateKb` (#142 review).
     */
    privateKbUrls?: { refusedHost?: (host: string) => boolean };
    /**
     * An approved proposal's KB (#125): its text sources only. One that has a
     * URL source by now (added in between) is left for an admin ingest, with
     * its permission check and limits (#125 review).
     */
    textOnly?: boolean;
    /**
     * The install's embedder (#125 §5): each entry is embedded into
     * vectors.json. Absent or failing, the index is still written and recall
     * uses word match for this KB.
     */
    embedder?: MemoryEmbeddingProvider;
    embedTimeoutMs?: number;
  } = {},
): Promise<IngestKnowledgebaseResult> {
  // A persona's private KB (#125, `noLinks`) is its own files: no links
  // anywhere in it, and no folder sources outside it.
  if (options.noLinks) {
    const linkError = privateKnowledgebaseLinkError(kbDir, kbId);
    if (linkError) return { ok: false, kbId, error: linkError };
  }
  const loaded = loadMindStoneKnowledgebase(kbDir, kbId);
  if (!loaded.ok) return { ok: false, kbId, error: loaded.error };
  const kb = loaded.kb;
  if (options.textOnly && kb.externalSources.length > 0) {
    return { ok: false, kbId, error: "it has an external source now; ingest it from the persona editor" };
  }
  if (options.noLinks && kb.externalSources.some((source) => source.type === "folder")) {
    return { ok: false, kbId, error: "a persona's private knowledge base can't read folders outside it; use sources/ or a URL source" };
  }
  let sourcePaths: string[];
  try {
    sourcePaths = walkMarkdownFiles(kb.sourcesDir, options.noLinks);
  } catch (error) {
    return { ok: false, kbId, error: error instanceof Error ? error.message : String(error) };
  }

  const externalDocuments: ExternalSourceDocument[] = [];
  for (const source of kb.externalSources) {
    try {
      if (source.type === "folder") {
        externalDocuments.push(...loadFolderSourceDocuments(source, kb.dir));
      } else {
        externalDocuments.push(await loadUrlSourceDocument(source, { now: options.now, timeoutMs: options.fetchTimeoutMs, maxBytes: options.maxFetchBytes, privateKb: options.privateKbUrls }));
      }
    } catch (error) {
      return { ok: false, kbId, error: `external source "${source.id}" failed: ${error instanceof Error ? error.message : String(error)}` };
    }
  }

  if (sourcePaths.length === 0 && externalDocuments.length === 0) {
    return { ok: false, kbId, error: `No markdown sources found under ${kb.sourcesDir} and no external sources declared` };
  }

  const maxSummaryChars = options.maxSummaryChars ?? DEFAULT_SUMMARY_CHARS;
  // A file placed on the host is indexed by its `##` sections, as before. An
  // uploaded document (#279) is indexed as parts that hold all of its text,
  // cited by its original file name, kept in its header, never by the name
  // the gateway stored it under.
  type LocalSource =
    | { entries: MindStoneKbIndexEntry[] }
    | { sourcePath: string; title: string; mtimeMs: number; parts: KbDocumentPart[] };
  const localSources: LocalSource[] = [];
  for (const path of sourcePaths) {
    const sourcePath = relative(kb.sourcesDir, path);
    const raw = readFileSync(path, "utf-8");
    const uploaded = uploadedDocumentHeader(sourcePath, raw.slice(0, 4096));
    if (uploaded) {
      // One large document at a time, with other work let in between.
      await yieldToEventLoop();
      localSources.push({
        sourcePath,
        title: uploaded.title,
        mtimeMs: statSync(path).mtimeMs,
        parts: splitDocumentIntoParts(raw.slice(uploaded.headerChars), { markdown: uploaded.type === "md" }),
      });
      continue;
    }
    localSources.push({
      entries: entriesFromParsedSource({
        sourcePath,
        parsed: parseSourceMarkdown(raw),
        citationBase: sourcePath,
        mtimeMs: statSync(path).mtimeMs,
        maxSummaryChars,
      }),
    });
  }
  const externalEntries: MindStoneKbIndexEntry[] = [];
  for (const document of externalDocuments) {
    externalEntries.push(...entriesFromParsedSource({
      sourcePath: document.sourcePath,
      parsed: parseSourceMarkdown(document.raw),
      titleHint: document.titleHint,
      // URL citations point at the URL itself; folder citations keep the
      // readable virtual path (the absolute path rides in `origin`).
      citationBase: document.sourcePath.startsWith("url:") ? document.origin : document.sourcePath,
      mtimeMs: document.mtimeMs,
      maxSummaryChars,
      origin: document.origin,
      sensitivity: document.sensitivity,
      fetchedAt: document.fetchedAt,
    }));
  }
  // The index holds at most KB_CHUNK_LIMITS.maxParts entries. Entries of
  // host-placed and external sources are always kept; uploaded documents take
  // the room that is left, oldest first, and a document that does not fit
  // whole is recorded in `partial`, never dropped without a word.
  let room = Math.max(0, KB_CHUNK_LIMITS.maxParts - externalEntries.length - localSources.reduce((sum, source) => sum + ("entries" in source ? source.entries.length : 0), 0));
  const cut: MindStoneKbIndexPartial["documents"] = [];
  const entries: MindStoneKbIndexEntry[] = [];
  for (const source of localSources) {
    if ("entries" in source) {
      entries.push(...source.entries);
      continue;
    }
    const take = Math.min(source.parts.length, room);
    room -= take;
    if (take < source.parts.length) cut.push({ sourcePath: source.sourcePath, title: source.title, parts: source.parts.length, indexedParts: take });
    if (take > 0) {
      await yieldToEventLoop();
      entries.push(...entriesFromDocumentParts({ ...source, take, maxSummaryChars }));
    }
  }
  entries.push(...externalEntries);
  const partial: MindStoneKbIndexPartial | undefined = cut.length ? { maxParts: KB_CHUNK_LIMITS.maxParts, documents: cut } : undefined;

  // Sections whose headings slug alike ("C++" and "C#", or "Example" twice)
  // would share an id, and so a vector (#125 §5 review): later ones get a suffix.
  const seenEntryIds = new Map<string, number>();
  for (const entry of entries) {
    const count = seenEntryIds.get(entry.entryId) ?? 0;
    seenEntryIds.set(entry.entryId, count + 1);
    if (count > 0) entry.entryId = `${entry.entryId}~${count + 1}`;
  }
  const index: MindStoneKbIndex = { kbId, ingestedAt: options.now, entries, ...(partial ? { partial } : {}) };
  await yieldToEventLoop();
  const text = `${JSON.stringify(index, null, 2)}\n`;
  await yieldToEventLoop();
  if (options.noLinks) {
    // A private KB (#125): written whole and moved into place, so a turn
    // reading it meanwhile never sees half a file. A global KB's index is
    // written in place as before (it may be a link an operator set up).
    const temp = join(kb.dir, `.index.json.${process.pid}.${Date.now().toString(36)}.tmp`);
    try {
      writeFileSync(temp, text, { flag: "wx" });
      renameSync(temp, kb.indexPath);
    } finally {
      rmSync(temp, { force: true });
    }
  } else {
    writeFileSync(kb.indexPath, text);
  }
  const vectors = await writeKbVectors({ kbDir: kb.dir, kbId, entries, indexText: text, indexPath: kb.indexPath, embedder: options.embedder, now: options.now, timeoutMs: options.embedTimeoutMs });
  return { ok: true, kbId, indexPath: kb.indexPath, entryCount: entries.length, sourceCount: sourcePaths.length + externalDocuments.length, vectors, ...(partial ? { partial } : {}) };
}

/**
 * The ingest that follows approving an agent-proposed private KB (#125): its
 * own files only and its text sources only, so nothing is fetched. One place
 * for the gateway and the CLI, so neither can drop a guard (#146 review).
 */
export function ingestApprovedPrivateKnowledgebase(
  kbRoot: string,
  kbId: string,
  options: { now?: string; embedder?: MemoryEmbeddingProvider } = {},
): Promise<IngestKnowledgebaseResult> {
  // Embedded like any other ingest (#125 §5), when the install has an embedder.
  return ingestMindStoneKnowledgebase(kbRoot, kbId, { now: options.now, noLinks: true, textOnly: true, embedder: options.embedder });
}

/**
 * A KB whose last document was removed (#279): its index and vectors are
 * removed too, so nothing of the removed text is recalled. Ingest refuses a
 * KB with no sources and would leave the old index in place. False when the
 * KB doesn't load or, for a private one, holds a link.
 */
export function clearKnowledgebaseIndex(kbDir: string, kbId: string, options: { noLinks?: boolean } = {}): boolean {
  if (options.noLinks && privateKnowledgebaseLinkError(kbDir, kbId)) return false;
  const loaded = loadMindStoneKnowledgebase(kbDir, kbId);
  if (!loaded.ok) return false;
  rmSync(loaded.kb.indexPath, { force: true });
  removeKbVectors(loaded.kb.dir);
  clearKbReembedState(loaded.kb.dir);
  return true;
}

/**
 * After a switch of embedding model (#151): embed again, from its index (no
 * source is read or fetched), the first KB whose vectors another model made,
 * among the global collections and every persona's private KBs. One KB a
 * call, at most `maxEntries` entries; a larger one keeps word match until
 * `kb ingest`. `claim` lets the caller skip a KB being ingested meanwhile. A
 * failed attempt keeps the old vectors (recall uses word match) and is tried
 * again for that model after KB_REEMBED_LIMITS.retryAfterMs. A failure that
 * cost something (the embedder refused the text, or stopped after embedding
 * some of it) counts: the wait doubles with each, and after
 * KB_REEMBED_LIMITS.maxFailures the KB isn't tried again for that model. An
 * embedder that can't be reached, or is limiting requests, only waits (#158).
 * The state is kept in the KB's `reembed.json`, so a restart keeps it; a state
 * for another model doesn't apply, and embedding the KB removes it.
 * `deferred` counts the stale KBs left for later (claimed, or waiting to be
 * retried): with none and nothing done, nothing is stale for this model.
 *
 * A User agent's own Documents (#767) comes as `store`, a target userAgentKnowledgebaseTargets made (any other object
 * is refused), with `dir` its own: read with links refused, only its own KB ids, and only after its folder is checked
 * to be inside its agent's folder; only the entries that agent's own turn may read are embedded (#530's rule,
 * turnReadableEntries). A KB with none has nothing to embed again: not a failure.
 */
export async function reembedStaleKnowledgebase(options: {
  kbDirs: Array<{ dir: string; personaId?: string; store?: UserAgentKnowledgebaseTarget }>;
  embedder: MemoryEmbeddingProvider;
  now?: string;
  maxEntries?: number;
  timeoutMs?: number;
  claim?: (target: { personaId?: string; kbId: string; storeKey?: string }) => (() => void) | undefined;
  /** Checked before anything is recorded for a KB: false (a User agent removed meanwhile, or the caller's job stopped) records nothing. */
  live?: () => boolean;
  /** Awaited before each entry is sent (#156 review): the caller holds the job while turns run. */
  beforeBatch?: () => Promise<void>;
  /** How a 429 pauses the job (#158); KB_REEMBED_LIMITS.rateLimit by default. */
  rateLimit?: { minMs: number; maxMs: number; maxWaits: number; maxTotalMs: number };
}): Promise<{ reembedded?: { kbId: string; personaId?: string; storeKey?: string; vectors: KbVectorsWriteResult; gaveUp?: true }; deferred: number }> {
  const maxEntries = options.maxEntries ?? KB_REEMBED_LIMITS.maxEntries;
  const spec = memoryEmbeddingSpec(options.embedder);
  const yieldTurn = () => new Promise<void>((resolve) => setImmediate(resolve));
  let deferred = 0;
  for (const { dir, personaId, store } of options.kbDirs) {
    // A User agent's store only through its own target, and only its own folder.
    if (store !== undefined && (!madeByUserAgentKnowledgebaseTargets(store) || store.dir !== dir)) {
      throw new TypeError("a User agent's knowledge base not listed by userAgentKnowledgebaseTargets is refused");
    }
    const noLinks = store ? store.noLinks : personaId !== undefined;
    const storeKey = store?.storeKey;
    await yieldTurn();
    if (store && !userAgentStoreHolds(store)) continue;
    for (const summary of discoverMindStoneKnowledgebases(dir)) {
      await yieldTurn();
      if (store && !store.only.includes(summary.id)) continue;
      if (summary.error || !summary.indexed || summary.entryCount > maxEntries) continue;
      if (noLinks && privateKnowledgebaseLinkError(dir, summary.id)) continue;
      if (store && !userAgentStoreHolds(store, summary.id)) continue;
      const loaded = loadMindStoneKnowledgebase(dir, summary.id);
      if (!loaded.ok) continue;
      const read = readKbIndexWithText(loaded.kb);
      if (!read) continue;
      const current = readKbVectors(loaded.kb.dir, read.text, options.embedder, { noLinks, decode: false });
      if (current.state !== "stale" || current.cause !== "model") {
        // Not stale for this model any more (embedded some other way, or its vectors
        // removed): an earlier state no longer applies (#158 review).
        clearKbReembedState(loaded.kb.dir);
        continue;
      }
      // What the agent's own turn may read, and only that, is sent to the embedder (#767, #530).
      const entries = store ? turnReadableEntries(loaded.kb, read.index.entries, { ownFilesOnly: store.ownFilesOnly }) : read.index.entries;
      if (entries.length === 0) {
        clearKbReembedState(loaded.kb.dir);
        continue;
      }
      const state = reembedState(loaded.kb.dir, spec, noLinks);
      // Given up on for this model: not waiting, so not deferred (#156 review).
      if (state?.gaveUp) continue;
      if (state?.nextAttemptAt && Date.parse(state.nextAttemptAt) > Date.now()) {
        deferred += 1;
        continue;
      }
      const release = options.claim ? options.claim({ personaId, kbId: summary.id, ...(storeKey ? { storeKey } : {}) }) : () => undefined;
      if (!release) {
        deferred += 1;
        continue;
      }
      const resetsAtStart = KB_REEMBED_RESETS.get(resolve(loaded.kb.dir)) ?? 0;
      try {
        const vectors = await writeKbVectors({
          kbDir: loaded.kb.dir,
          kbId: summary.id,
          entries,
          indexText: read.text,
          indexPath: loaded.kb.indexPath,
          embedder: options.embedder,
          now: options.now,
          timeoutMs: options.timeoutMs ?? KB_REEMBED_LIMITS.timeoutMs,
          keepOnFailure: true,
          // One entry a request: a one-at-a-time embedder answers a turn's own
          // request after at most two entries, one per running job.
          batchSize: 1,
          beforeBatch: options.beforeBatch,
          rateLimit: options.rateLimit ?? KB_REEMBED_LIMITS.rateLimit,
        });
        // A User agent removed meanwhile: nothing more is written into its store (#767).
        if (options.live && !options.live()) return { deferred };
        // An ingest that finished meanwhile left nothing to retry (#158 review).
        const reread = readKbIndexWithText(loaded.kb);
        const stillStale = ((now) => now.state === "stale" && now.cause === "model")(
          reread ? readKbVectors(loaded.kb.dir, reread.text, options.embedder, { noLinks, decode: false }) : { state: "missing" as const },
        );
        if (vectors.state === "ready" || !stillStale) {
          // Nothing to record.
        } else if (vectors.superseded) {
          // A newer ingest won: not a failure of the embedder (#156 review).
        } else {
          // A failure that cost something counts, and the wait doubles; an
          // outage or a 429 costs nothing and only waits (#158).
          // Free only when nothing was embedded and the embedder was out of reach or
          // limiting requests; anything else, or no cause at all, counts (#158 review).
          const free = (vectors.cause === "unavailable" || vectors.cause === "rate-limited") && !((vectors.embedded ?? 0) > 0);
          const counts = !free;
          // An admin reset while this attempt ran: it started before the embedder was
          // fixed, so it records nothing and the next owner chat tries again (#166).
          if ((KB_REEMBED_RESETS.get(resolve(loaded.kb.dir)) ?? 0) !== resetsAtStart) {
            return { reembedded: { kbId: summary.id, personaId, ...(storeKey ? { storeKey } : {}), vectors }, deferred };
          }
          // Read again now: a reset during this attempt starts the count afresh (#164).
          const failures = (reembedState(loaded.kb.dir, spec, noLinks)?.failures ?? 0) + (counts ? 1 : 0);
          const gaveUp = counts && failures >= KB_REEMBED_LIMITS.maxFailures;
          const next: KbReembedState = {
            version: 1,
            spec,
            failures,
            ...(gaveUp
              ? { gaveUp: true as const }
              : { nextAttemptAt: new Date(Date.now() + KB_REEMBED_LIMITS.retryAfterMs * 2 ** Math.max(0, failures - 1)).toISOString() }),
            reason: vectors.reason,
            updatedAt: new Date(Date.now()).toISOString(),
          };
          if (writeKbReembedState(loaded.kb.dir, next)) KB_REEMBED_STATE_FALLBACK.delete(loaded.kb.dir);
          else KB_REEMBED_STATE_FALLBACK.set(loaded.kb.dir, next);
          if (gaveUp) return { reembedded: { kbId: summary.id, personaId, ...(storeKey ? { storeKey } : {}), vectors, gaveUp: true }, deferred };
        }
        return { reembedded: { kbId: summary.id, personaId, ...(storeKey ? { storeKey } : {}), vectors }, deferred };
      } finally {
        release();
      }
    }
  }
  return { deferred };
}

/** A background re-embed after a model switch (#151): nobody waits on it, so it gets a longer budget. */
export const KB_REEMBED_LIMITS = {
  maxEntries: 512,
  timeoutMs: 600_000,
  retryAfterMs: 30 * 60_000,
  maxFailures: KB_REEMBED_MAX_FAILURES,
  /** A turn running longer than this no longer holds the re-embed back: it may never end (#158). */
  turnWaitMs: 10 * 60_000,
  /**
   * A 429 pauses the job: Retry-After within 30 s to 5 minutes, up to 5 times
   * in a row, and 30 minutes of waiting in all per run (#158).
   */
  rateLimit: { minMs: 30_000, maxMs: 5 * 60_000, maxWaits: 5, maxTotalMs: 30 * 60_000 },
};

/**
 * Waits while turns in flight (their start times, read each time) hold a
 * background re-embed back (#156 review, #158): the gateway's `beforeBatch`.
 */
export async function waitWhileTurnsRun(starts: () => Iterable<number>, pollMs = 200): Promise<void> {
  while (turnsHoldReembed(starts())) await new Promise<void>((resolve) => setTimeout(resolve, pollMs));
}

/**
 * Clears a KB's re-embed state, so the next owner chat tries it again (#158
 * review): the admin's reset after fixing the embedder. False if there is no
 * such KB, or a private one is linked.
 */
export function resetKnowledgebaseReembed(
  kbDir: string,
  kbId: string,
  options: { noLinks?: boolean } = {},
): "reset" | "not_found" | "not_cleared" {
  if (options.noLinks && privateKnowledgebaseLinkError(kbDir, kbId)) return "not_found";
  // Exactly a KB the listing shows (#164, #166): the folder's own name (a case-folding
  // filesystem would find "GARAGE" for "garage"), a folder and not a link, never a dot folder.
  if (kbId.startsWith(".")) return "not_found";
  try {
    if (!readdirSync(kbDir, { withFileTypes: true }).some((entry) => entry.name === kbId && entry.isDirectory())) return "not_found";
  } catch {
    return "not_found";
  }
  const loaded = loadMindStoneKnowledgebase(kbDir, kbId);
  if (!loaded.ok) return "not_found";
  const key = resolve(loaded.kb.dir);
  KB_REEMBED_RESETS.set(key, (KB_REEMBED_RESETS.get(key) ?? 0) + 1);
  clearKbReembedState(loaded.kb.dir);
  // A state that couldn't be removed (a read-only folder) would still apply: say so (#164 review).
  // Anything the reader ignores (a folder in its place, #166) doesn't.
  return readKbReembedState(loaded.kb.dir, { noLinks: options.noLinks }) ? "not_cleared" : "reset";
}

/**
 * The Admin's retry for User agents' Documents (#767): clears the re-embed state of one User agent's own Documents
 * KB, through its own target (any other object is refused) and only after its folder is checked to be inside its
 * agent's folder. "reset" when a state was there and is gone, "none" when there was none (or no such KB),
 * "not_cleared" when it couldn't be removed.
 */
export function resetUserAgentKnowledgebaseReembed(store: UserAgentKnowledgebaseTarget): "reset" | "none" | "not_cleared" {
  if (!madeByUserAgentKnowledgebaseTargets(store)) throw new TypeError("a User agent's knowledge base not listed by userAgentKnowledgebaseTargets is refused");
  let outcome: "reset" | "none" | "not_cleared" = "none";
  for (const kbId of store.only) {
    if (!userAgentStoreHolds(store, kbId)) continue;
    const kbDir = join(store.dir, kbId);
    if (!readKbReembedState(kbDir, { noLinks: store.noLinks }) && !KB_REEMBED_STATE_FALLBACK.has(kbDir)) continue;
    const result = resetKnowledgebaseReembed(store.dir, kbId, { noLinks: store.noLinks });
    if (result === "not_cleared") return "not_cleared";
    if (result === "reset") outcome = "reset";
  }
  return outcome;
}

/** What the doctor shows for User agents' Documents knowledge bases (#767): counts only, never an agent or a KB. */
export type UserAgentKnowledgebaseVectorCounts = {
  /** User agents listed in the agent index. */
  listed: number;
  /** Stores looked at (at most `limit`), and the rest. */
  checked: number;
  notChecked: number;
  /** Embedded for the install's model (or nothing a turn reads is left to embed). */
  current: number;
  /** Made with another model, and the gateway will embed them again. */
  waiting: number;
  /** Given up for this model after KB_REEMBED_LIMITS.maxFailures counted failures. */
  gaveUp: number;
  /** More than KB_REEMBED_LIMITS.maxEntries entries: a re-ingest embeds them. */
  tooLarge: number;
  /** A store refused, a link in the KB, or a kb.json or index.json that can't be read. */
  unreadable: number;
  /** No Documents knowledge base yet, or one with no index. */
  noDocuments: number;
  /** No vectors for its current index (not embedded at ingest, or made for an older index): a re-ingest embeds them. */
  notEmbedded: number;
};

/**
 * The vectors state of every listed User agent's own Documents knowledge base (#767), from the same targets the
 * re-embed uses (userAgentKnowledgebaseTargets) and the same reads (header only, links refused): no embedder call.
 * At most `limit` stores (200 by default) are read; the rest are counted in `notChecked`.
 */
export function userAgentKnowledgebaseVectorCounts(
  config: MindStoneConfig | undefined,
  embedder: { id: string; model: string },
  options: { paths?: MindStoneRuntimePaths; limit?: number } = {},
): UserAgentKnowledgebaseVectorCounts {
  const limit = options.limit ?? USER_AGENT_KB_DOCTOR_LIMIT;
  const { targets, listed, refused } = userAgentKnowledgebaseTargets(config, { paths: options.paths });
  const counts: UserAgentKnowledgebaseVectorCounts = { listed, checked: 0, notChecked: 0, current: 0, waiting: 0, gaveUp: 0, tooLarge: 0, unreadable: 0, noDocuments: 0, notEmbedded: 0 };
  let budget = Math.max(0, limit - refused);
  counts.checked = Math.min(refused, limit);
  counts.unreadable = counts.checked;
  counts.notChecked = Math.max(0, refused - limit);
  const spec = memoryEmbeddingSpec(embedder);
  for (const store of targets) {
    if (budget <= 0) {
      counts.notChecked += 1;
      continue;
    }
    budget -= 1;
    counts.checked += 1;
    counts[userAgentKnowledgebaseVectorState(store, embedder, spec)] += 1;
  }
  // `listed` counts every agent the index lists; one whose own turn reads no own Documents folder has no target, so it
  // is in none of the categories and the categories can add up to less than `listed`.
  return counts;
}

/** The doctor's cap on User agents' Documents knowledge bases read in one run (#767). */
export const USER_AGENT_KB_DOCTOR_LIMIT = 200;

function userAgentKnowledgebaseVectorState(
  store: UserAgentKnowledgebaseTarget,
  embedder: { id: string; model: string },
  spec: string,
): "current" | "waiting" | "gaveUp" | "tooLarge" | "unreadable" | "noDocuments" | "notEmbedded" {
  const kbId = store.only[0];
  if (kbId === undefined) return "noDocuments";
  // Only a KB folder that isn't there (ENOENT) is "no Documents yet"; any other error (a folder that can't be listed,
  // for one) is "can't be read".
  let kbMissing = false;
  try {
    lstatSync(join(store.dir, kbId));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") return "unreadable";
    kbMissing = true;
  }
  if (kbMissing) {
    // Not made yet: fine, unless the folder that would hold it is a link out of the store.
    try {
      lstatSync(store.dir);
    } catch {
      return "noDocuments";
    }
    return userAgentStoreHolds(store) ? "noDocuments" : "unreadable";
  }
  if (!userAgentStoreHolds(store, kbId) || (store.noLinks && privateKnowledgebaseLinkError(store.dir, kbId))) return "unreadable";
  const loaded = loadMindStoneKnowledgebase(store.dir, kbId);
  if (!loaded.ok) return "unreadable";
  // A sources folder that can't be listed is "can't be read", as every job counts it, whatever its vectors.
  try {
    readdirSync(join(loaded.kb.dir, "sources"));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") return "unreadable";
  }
  if (!existsSync(loaded.kb.indexPath)) return "noDocuments";
  const read = readKbIndexWithText(loaded.kb);
  if (!read) return "unreadable";
  const current = readKbVectors(loaded.kb.dir, read.text, embedder, { noLinks: store.noLinks, decode: false });
  if (current.state === "ready") return "current";
  if (current.state !== "stale" || current.cause !== "model") return "notEmbedded";
  if (turnReadableEntries(loaded.kb, read.index.entries, { ownFilesOnly: store.ownFilesOnly }).length === 0) return "current";
  if (read.index.entries.length > KB_REEMBED_LIMITS.maxEntries) return "tooLarge";
  return reembedState(loaded.kb.dir, spec, store.noLinks)?.gaveUp ? "gaveUp" : "waiting";
}

/** Resets per KB folder (#166): an attempt that was running when one came records nothing. */
const KB_REEMBED_RESETS = new Map<string, number>();

/** Whether turns in flight (their start times) hold a background re-embed back (#156 review, #158). */
export function turnsHoldReembed(starts: Iterable<number>, now = Date.now(), waitMs = KB_REEMBED_LIMITS.turnWaitMs): boolean {
  for (const started of starts) if (now - started < waitMs) return true;
  return false;
}

/**
 * A KB's re-embed state for the Console (#158 review): only while the KB is
 * still stale for the install's model, the only case the gateway acts on.
 */
export function knowledgebaseReembedState(
  kbDir: string,
  kbId: string,
  embedder: { id: string; model: string },
  noLinks = false,
): KbReembedState | undefined {
  const loaded = loadMindStoneKnowledgebase(kbDir, kbId);
  if (!loaded.ok) return undefined;
  const state = reembedState(loaded.kb.dir, memoryEmbeddingSpec(embedder), noLinks);
  if (!state) return undefined;
  const read = readKbIndexWithText(loaded.kb);
  const current = read ? readKbVectors(loaded.kb.dir, read.text, embedder, { noLinks, decode: false }) : undefined;
  return current?.state === "stale" && current.cause === "model" ? state : undefined;
}

/** The re-embed state that applies to a KB for `spec`, if any (#158). */
export function reembedState(kbDir: string, spec: string, noLinks = false): KbReembedState | undefined {
  const kept = KB_REEMBED_STATE_FALLBACK.get(kbDir);
  const state = kept?.spec === spec ? kept : readKbReembedState(kbDir, { noLinks });
  return state?.spec === spec ? state : undefined;
}

export function readMindStoneKbIndex(kb: MindStoneKnowledgebase): MindStoneKbIndex | undefined {
  return readKbIndexWithText(kb)?.index;
}

/** The index and its text as read, which the vectors are checked against (#125 §5). */
function readKbIndexWithText(kb: MindStoneKnowledgebase): { index: MindStoneKbIndex; text: string } | undefined {
  if (!existsSync(kb.indexPath)) return undefined;
  try {
    const text = readFileSync(kb.indexPath, "utf-8");
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== "object" || !Array.isArray((parsed as MindStoneKbIndex).entries)) return undefined;
    return { index: parsed as MindStoneKbIndex, text };
  } catch {
    return undefined;
  }
}

/**
 * Per-source ingest/index state. Staleness: KB-local + folder sources compare
 * real file mtimes; url sources go stale when `refreshMs` has elapsed since
 * their recorded fetchedAt (absent refreshMs = manual refresh, never
 * auto-stale). Re-running `kb ingest` refreshes everything.
 */
export function mindStoneKbStatus(
  kbDir: string,
  kbId: string,
  options: {
    now?: number;
    /** The install's embedder now (provider id and model); absent when none is configured. */
    embedder?: { id: string; model: string };
    noLinks?: boolean;
  } = {},
): MindStoneKbStatus | { kbId: string; error: string } {
  const loaded = loadMindStoneKnowledgebase(kbDir, kbId);
  if (!loaded.ok) return { kbId, error: loaded.error };
  const kb = loaded.kb;
  const read = readKbIndexWithText(kb);
  const index = read?.index;
  const sourcePaths = walkMarkdownFiles(kb.sourcesDir);
  const indexedBySource = new Map<string, MindStoneKbIndexEntry[]>();
  for (const entry of index?.entries ?? []) {
    const list = indexedBySource.get(entry.sourcePath) ?? [];
    list.push(entry);
    indexedBySource.set(entry.sourcePath, list);
  }

  const sources: MindStoneKbSourceStatus[] = [];
  for (const path of sourcePaths) {
    const sourcePath = relative(kb.sourcesDir, path);
    const entries = indexedBySource.get(sourcePath);
    indexedBySource.delete(sourcePath);
    if (!entries?.length) {
      sources.push({ sourceId: sourcePath, sourcePath, state: "unindexed", entryCount: 0 });
      continue;
    }
    const stale = statSync(path).mtimeMs > Math.max(...entries.map((entry) => entry.sourceMtimeMs));
    sources.push({ sourceId: sourcePath, sourcePath, state: stale ? "stale" : "indexed", entryCount: entries.length });
  }

  // External sources (issue #23): consume their indexed entries by prefix so
  // they never misreport as "missing" local files.
  const now = options.now ?? Date.now();
  for (const source of kb.externalSources) {
    const prefix = `${source.type}:${source.id}`;
    const externalEntries = new Map<string, MindStoneKbIndexEntry[]>();
    for (const [sourcePath, entries] of indexedBySource) {
      if (sourcePath === prefix || sourcePath.startsWith(`${prefix}/`)) {
        externalEntries.set(sourcePath, entries);
        indexedBySource.delete(sourcePath);
      }
    }
    if (externalEntries.size === 0) {
      sources.push({ sourceId: prefix, sourcePath: prefix, state: "unindexed", entryCount: 0 });
      continue;
    }
    for (const [sourcePath, entries] of externalEntries) {
      let state: MindStoneKbSourceStatus["state"] = "indexed";
      if (source.type === "folder") {
        const origin = entries[0]?.origin;
        if (!origin || !existsSync(origin)) state = "missing";
        else if (statSync(origin).mtimeMs > Math.max(...entries.map((entry) => entry.sourceMtimeMs))) state = "stale";
      } else if (source.refreshMs) {
        const fetchedAt = entries[0]?.fetchedAt ? Date.parse(entries[0].fetchedAt) : 0;
        if (now - fetchedAt > source.refreshMs) state = "stale";
      }
      sources.push({ sourceId: sourcePath, sourcePath, state, entryCount: entries.length });
    }
  }

  for (const [sourcePath, entries] of indexedBySource) {
    sources.push({ sourceId: sourcePath, sourcePath, state: "missing", entryCount: entries.length });
  }

  return {
    kbId,
    dir: kb.dir,
    indexed: Boolean(index),
    ingestedAt: index?.ingestedAt,
    entryCount: index?.entries.length ?? 0,
    // All sources represented in the matrix — local files, external
    // folder/url sources, and indexed-but-missing leftovers (#23 QA fix:
    // aggregate counts must agree with the per-source rows, not just local).
    sourceCount: sources.length,
    staleCount: sources.filter((source) => source.state !== "indexed").length,
    sources,
    vectors: read
      ? withReembedState(kbVectorsStatus(readKbVectors(kb.dir, read.text, options.embedder, { noLinks: options.noLinks })), kb.dir, options)
      : { state: "missing", reason: "not indexed yet" },
    ...(index?.partial && Array.isArray(index.partial.documents) && index.partial.documents.length ? { partial: index.partial } : {}),
  };
}

/** A KB stale after a model switch shows what the re-embed did about it (#158). */
function withReembedState(
  status: MindStoneKbVectorsStatus,
  kbDir: string,
  options: { embedder?: { id: string; model: string }; noLinks?: boolean },
): MindStoneKbVectorsStatus {
  if (status.state !== "stale" || !options.embedder || !status.reason?.endsWith(KB_REEMBED_NOTE)) return status;
  const state = reembedState(kbDir, memoryEmbeddingSpec(options.embedder), options.noLinks);
  if (!state) return status;
  const reembed = {
    failures: state.failures,
    ...(state.gaveUp ? { gaveUp: true as const } : { nextAttemptAt: state.nextAttemptAt }),
    ...(state.reason ? { reason: state.reason } : {}),
  };
  const reason = state.gaveUp
    ? `${status.reason.slice(0, -KB_REEMBED_NOTE.length)} (the gateway stopped embedding it again after ${state.failures} failures${state.reason ? `: ${state.reason}` : ""})`
    : status.reason;
  return { ...status, reason, reembed };
}

/**
 * The index entries a turn may read (#530): never a part of a removed document, and with `ownFilesOnly` (a User
 * agent's own Documents) only entries of files in the KB's own `sources` folder. The one rule for the recall reader
 * and the background re-embed of a User agent's Documents (#767).
 */
function turnReadableEntries(kb: MindStoneKnowledgebase, entries: MindStoneKbIndexEntry[], options: { ownFilesOnly?: boolean }): MindStoneKbIndexEntry[] {
  const gone = new Map<string, boolean>();
  const own = new Map<string, boolean>();
  return entries.filter((entry) => {
    // A removed document's parts are in the index until it is made again: never read meanwhile.
    if (uploadedDocumentGone(kb.sourcesDir, entry, gone)) return false;
    if (options.ownFilesOnly && (externalSourceEntry(entry) || !ownSourceFile(kb.sourcesDir, entry, own))) return false;
    return true;
  });
}

/**
 * Whether a User agent's target is still inside its own store (#767), checked before its folder or a KB in it is read
 * or written. Refused unless all of these hold when it is called: the agent's folder resolves to
 * `<real path of the data folder's agents folder>/<id>` itself (so a link swapped in for the agent's folder, to another
 * agent's or anywhere else, is refused); the knowledge bases folder resolves inside it; and the KB folder (with `kbId`)
 * is a real folder, not a link, that resolves to itself there. A change made on the host after this check, up to the
 * job's last read or write, is not seen (the host data folder is the trust boundary).
 */
function userAgentStoreHolds(store: UserAgentKnowledgebaseTarget, kbId?: string): boolean {
  try {
    const root = realpathSync.native(store.agentRoot);
    if (root !== join(realpathSync.native(join(store.paths.dataDir, "agents")), store.storeKey)) return false;
    const dir = realpathSync.native(store.dir);
    if (!dir.startsWith(root + sep)) return false;
    if (kbId === undefined) return true;
    const kbDir = join(store.dir, kbId);
    const stats = lstatSync(kbDir);
    if (!stats.isDirectory() || stats.isSymbolicLink()) return false;
    return realpathSync.native(kbDir) === join(dir, kbId);
  } catch {
    return false;
  }
}

/** An index entry of a folder or URL source a kb.json names, not of a file in the KB's own `sources` folder. */
function externalSourceEntry(entry: MindStoneKbIndexEntry): boolean {
  return entry.origin !== undefined || /^(folder|url):/.test(entry.sourcePath);
}

/**
 * Whether an index entry's source file is the KB's own (#530): a file, not a link, really inside its `sources` folder
 * (a folder above it that is a link to elsewhere is caught by the real path). Missing or unreadable: not its own.
 */
function ownSourceFile(sourcesDir: string, entry: MindStoneKbIndexEntry, seen: Map<string, boolean>): boolean {
  let own = seen.get(entry.sourcePath);
  if (own === undefined) {
    try {
      const path = join(sourcesDir, entry.sourcePath);
      const stats = lstatSync(path);
      own = stats.isFile() && !stats.isSymbolicLink();
      if (own) own = realpathSync.native(path).startsWith(realpathSync.native(sourcesDir) + sep);
    } catch {
      own = false;
    }
    seen.set(entry.sourcePath, own);
  }
  return own;
}

/**
 * Whether an index entry's document is gone (#279): a part of an uploaded
 * document whose stored file is no longer under `sources/`. A removed
 * document stops being recalled and searched at once, before the index is
 * made again. Entries of other sources are never left out here.
 */
function uploadedDocumentGone(sourcesDir: string, entry: MindStoneKbIndexEntry, seen: Map<string, boolean>): boolean {
  if (typeof entry.part !== "number") return false;
  let gone = seen.get(entry.sourcePath);
  if (gone === undefined) {
    try {
      gone = !lstatSync(join(sourcesDir, entry.sourcePath)).isFile();
    } catch {
      gone = true;
    }
    seen.set(entry.sourcePath, gone);
  }
  return gone;
}

export type KbSearchResult =
  | { ok: true; kbId: string; query: string; hits: MindStoneKbSearchHit[] }
  | { ok: false; kbId: string; error: string };

/** Dedicated KB search path: lexical scoring over indexed entries; every hit carries its citation. */
export function searchMindStoneKnowledgebase(kbDir: string, kbId: string, query: string, options: { limit?: number } = {}): KbSearchResult {
  const loaded = loadMindStoneKnowledgebase(kbDir, kbId);
  if (!loaded.ok) return { ok: false, kbId, error: loaded.error };
  const index = readMindStoneKbIndex(loaded.kb);
  if (!index) return { ok: false, kbId, error: `Knowledgebase "${kbId}" has no index — run: mindstone kb ingest ${kbId}` };
  const limit = options.limit ?? 8;
  // The knowledge bases' own word rule, as a turn's recall uses (#279).
  const asked = questionWords(query);
  const gone = new Map<string, boolean>();
  const hits = index.entries
    .filter((entry) => !uploadedDocumentGone(loaded.kb.sourcesDir, entry, gone))
    .map((entry) => ({ entry, score: wordMatchScore(asked, `${entry.sourceTitle ?? ""} ${entry.section ?? ""} ${entry.text}`) }))
    .filter((hit) => hit.score > 0)
    .sort((a, b) => b.score - a.score || a.entry.entryId.localeCompare(b.entry.entryId))
    .slice(0, limit);
  return { ok: true, kbId, query, hits };
}

/**
 * The ids of the collections whose kb.json loads: what
 * `discoverMindStoneKnowledgebases` finds without an error, without reading
 * any index or source (#160 review: the persona catalog runs every owner turn).
 */
export function loadableKnowledgebaseIds(kbDir: string): string[] {
  if (!existsSync(kbDir)) return [];
  return readdirSync(kbDir, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && !entry.name.startsWith(".") && loadMindStoneKnowledgebase(kbDir, entry.name).ok)
    .map((entry) => entry.name);
}

export function discoverMindStoneKnowledgebases(kbDir: string): MindStoneKnowledgebaseSummary[] {
  if (!existsSync(kbDir)) return [];
  const summaries: MindStoneKnowledgebaseSummary[] = [];
  for (const entry of readdirSync(kbDir, { withFileTypes: true })) {
    // A dot folder is a staging folder from an admin write (#125), never a real one.
    if (!entry.isDirectory() || entry.name.startsWith(".")) continue;
    const loaded = loadMindStoneKnowledgebase(kbDir, entry.name);
    if (loaded.ok) {
      const index = readMindStoneKbIndex(loaded.kb);
      // #23 QA fix: count external sources too, without running providers
      // (no network, no folder reads): indexed source paths ∪ local files,
      // plus declared external sources that have no indexed entries yet.
      const indexedPaths = new Set((index?.entries ?? []).map((indexEntry) => indexEntry.sourcePath));
      const localPaths = walkMarkdownFiles(loaded.kb.sourcesDir).map((path) => relative(loaded.kb.sourcesDir, path));
      const distinct = new Set([...indexedPaths, ...localPaths]);
      const declaredUnindexed = loaded.kb.externalSources.filter((source) => {
        const prefix = `${source.type}:${source.id}`;
        return ![...indexedPaths].some((path) => path === prefix || path.startsWith(`${prefix}/`));
      }).length;
      summaries.push({
        id: loaded.kb.id,
        name: loaded.kb.name,
        version: loaded.kb.version,
        description: loaded.kb.description,
        dir: loaded.kb.dir,
        indexed: Boolean(index),
        entryCount: index?.entries.length ?? 0,
        sourceCount: distinct.size + declaredUnindexed,
      });
    } else {
      summaries.push({
        id: entry.name,
        name: entry.name,
        dir: join(kbDir, entry.name),
        indexed: false,
        entryCount: 0,
        sourceCount: 0,
        error: loaded.error,
      });
    }
  }
  return summaries.sort((a, b) => a.id.localeCompare(b.id));
}

/**
 * One recall document's entries with their vectors (#125 §5), for ranking the
 * document by meaning. Kept beside the documents, never in their metadata, so
 * vectors don't reach recall events or usage logs.
 */
export type KnowledgebaseDocumentVectors = {
  dimension: number;
  /** The document's text with its section lines left out, and those lines with each entry's vector. */
  header: string[];
  footer: string[];
  entries: Array<{ line: string; citation: string; vector: Float32Array }>;
};

export type KnowledgebaseRecall = {
  documents: MemoryDocument[];
  /**
   * Recall document id -> its vectors, for KBs whose vectors match the
   * install's embedder. Read on first call only, so a turn that doesn't rank
   * by meaning never reads vectors.json (#125 §5 review).
   */
  vectors: () => Map<string, KnowledgebaseDocumentVectors>;
  /**
   * For a part of an uploaded document (#279), by recall document id: what a
   * question's words are matched against. The document's title, the part's
   * heading and its text, without the lines recall adds around it, so the
   * "10" of "(part 3 of 10)" is not a word of the part.
   */
  partWordText?: Map<string, string>;
  /** The knowledge bases folder a recall document was read from, by its id: the folder its KB's name is read from. */
  kbDirOf?: (documentId: string) => string | undefined;
};

type VectorLoader = (into: Map<string, KnowledgebaseDocumentVectors>) => void;

/**
 * How a turn's KB recall is read: the turn's own agent store, which must be the one its knowledge bases were decided
 * for, and the install's embedder (provider id and model; vectors made with another are left out).
 */
export type KnowledgebaseRecallOptions = {
  paths: MindStoneRuntimePaths;
  embedder?: { id: string; model: string };
};

/**
 * KB participation in Auto Recall: one summary+pointer MemoryDocument per indexed source
 * (kind "kb"). Summaries and citations only — full content stays behind `mindstone kb search`.
 *
 * What is read is the turn's `TurnKnowledgebases` (knowledgebasesForTurn, turn.ts), and nothing else: its folders in
 * order, each with its own list, narrowing and rules. #125: a persona's private KBs have ids
 * `pkb:<personaId>:<kbId>:<source>`, never `kb:`, so a private KB can't be mistaken for a global one with the same id.
 */
export function discoverKnowledgebaseRecallDocuments(sources: TurnKnowledgebases, options: KnowledgebaseRecallOptions): MemoryDocument[] {
  return discoverKnowledgebaseRecall(sources, options).documents;
}

/** The recall documents, plus each one's entry vectors where the KB has usable ones (#125 §5). */
export function discoverKnowledgebaseRecall(sources: TurnKnowledgebases, options: KnowledgebaseRecallOptions): KnowledgebaseRecall {
  // Only what knowledgebasesForTurn made: a copy or a spread with other folders is refused before anything is read.
  if (!madeByKnowledgebasesForTurn(sources)) throw new TypeError("knowledge bases not decided by knowledgebasesForTurn are refused");
  // And only for the store it was made for: one agent's knowledge bases are never read in another agent's turn.
  if (!knowledgebasesMadeForStore(sources, options.paths)) throw new TypeError("knowledge bases decided for another agent store are refused");
  const loaders: VectorLoader[] = [];
  let vectors: Map<string, KnowledgebaseDocumentVectors> | undefined;
  const dirs = new Map<string, string>();
  const recall: KnowledgebaseRecall = {
    documents: [],
    vectors: () => {
      if (!vectors) {
        vectors = new Map();
        for (const load of loaders) load(vectors);
      }
      return vectors;
    },
    kbDirOf: (documentId) => dirs.get(documentId),
  };
  for (const folder of sources.folders) {
    knowledgebaseRecallDocuments(recall, loaders, dirs, folder.dir, {
      only: folder.only,
      step: folder.step,
      embedder: options.embedder,
      noLinks: folder.noLinks,
      ownFilesOnly: folder.ownFilesOnly,
      idPrefix: folder.idPrefix,
      label: folder.label,
      titleTag: folder.titleTag,
      searchCommand: folder.searchCommand,
      personaId: folder.personaId,
    });
  }
  return recall;
}

function knowledgebaseRecallDocuments(recall: KnowledgebaseRecall, loaders: VectorLoader[], dirs: Map<string, string>, kbDir: string, options: {
  only?: readonly string[];
  step?: readonly string[];
  embedder?: { id: string; model: string };
  /** Private KBs: a KB whose kb.json, index.json or vectors.json is a link is left out. */
  noLinks?: boolean;
  /** Only the KB's own files: entries of folder and URL sources are left out. */
  ownFilesOnly?: boolean;
  idPrefix: string;
  label: string;
  titleTag: string;
  searchCommand: string;
  personaId?: string;
}): void {
  const summaries = discoverMindStoneKnowledgebases(kbDir);
  let only = options.only ? new Set(options.only) : undefined;
  const named = (options.step ?? []).filter((id) => summaries.some((summary) => summary.id === id));
  if (named.length) only = new Set(only ? named.filter((id) => only!.has(id)) : named);
  for (const summary of summaries) {
    if (summary.error || !summary.indexed) continue;
    if (only && !only.has(summary.id)) continue;
    if (options.noLinks && privateKnowledgebaseLinkError(kbDir, summary.id)) continue;
    const loaded = loadMindStoneKnowledgebase(kbDir, summary.id);
    if (!loaded.ok) continue;
    const read = readKbIndexWithText(loaded.kb);
    if (!read) continue;
    const index = read.index;
    const forVectors: Array<{ id: string; entries: MindStoneKbIndexEntry[]; lines: string[]; header: string[]; footer: string[] }> = [];
    const bySource = new Map<string, MindStoneKbIndexEntry[]>();
    for (const entry of turnReadableEntries(loaded.kb, index.entries, { ownFilesOnly: options.ownFilesOnly })) {
      const list = bySource.get(entry.sourcePath) ?? [];
      list.push(entry);
      bySource.set(entry.sourcePath, list);
    }
    for (const [sourcePath, entries] of bySource) {
      const title = entries[0].sourceTitle ?? sourcePath;
      const origin = entries[0].origin;
      const sensitivity = entries[0].sensitivity;
      const header = [
        `${options.label} "${summary.name}" (${summary.id}) — source: ${entries[0].displayName ?? sourcePath}`,
        // AC3 (#23): KB hits are REFERENCE MATERIAL, not memory — stated in
        // the injected text itself so the model treats it accordingly.
        `Reference material (not memory): cite sources when used.${sensitivity ? ` Sensitivity: ${sensitivity}.` : ""}`,
      ];
      if (entries.every((entry) => typeof entry.part === "number")) {
        // An uploaded document (#279): one recall document a part, holding the
        // part's text whole under the same header, so the passage that matches
        // the question is what the model reads. `kbSource` names the document
        // the part belongs to: the provider shows a few parts of one document a turn.
        const kbSource = `${options.idPrefix}${summary.id}:${sourcePath}`;
        const footer = [`Other parts of this document can be searched: ${options.searchCommand} ${summary.id} "<query>"`];
        for (const entry of entries) {
          const line = `- ${entry.citation}: ${entry.text}`;
          const id = `${kbSource}#part-${String(entry.part).padStart(5, "0")}`;
          dirs.set(id, kbDir);
          recall.documents.push({
            id,
            kind: "kb",
            title: `[${options.titleTag} ${summary.name}] ${title}`,
            path: join(loaded.kb.sourcesDir, sourcePath),
            text: [...header, line, ...footer].join("\n"),
            metadata: {
              kbId: summary.id,
              ...(options.personaId ? { personaId: options.personaId, privateKnowledgebase: true } : {}),
              sourcePath,
              citations: [entry.citation],
              kbSource,
              part: entry.part,
              ...(typeof entry.parts === "number" ? { parts: entry.parts } : {}),
            },
          });
          (recall.partWordText ??= new Map()).set(id, `${title}\n${entry.section ?? ""}\n${entry.text}`);
          forVectors.push({ id, entries: [entry], lines: [line], header, footer });
        }
        continue;
      }
      const lines = entries.map((entry) => `- ${entry.citation}: ${entry.summary}`);
      const footer = [`Full content: ${options.searchCommand} ${summary.id} "<query>"`];
      const id = `${options.idPrefix}${summary.id}:${sourcePath}`;
      dirs.set(id, kbDir);
      recall.documents.push({
        id,
        kind: "kb",
        title: `[${options.titleTag} ${summary.name}] ${title}`,
        // External sources live at their origin (real folder path / URL);
        // KB-local sources under sources/.
        path: origin ?? join(loaded.kb.sourcesDir, sourcePath),
        text: [...header, lines.join("\n"), ...footer].join("\n"),
        metadata: {
          kbId: summary.id,
          ...(options.personaId ? { personaId: options.personaId, privateKnowledgebase: true } : {}),
          sourcePath,
          citations: entries.map((entry) => entry.citation),
          ...(origin ? { origin } : {}),
          ...(sensitivity ? { sensitivity } : {}),
        },
      });
      forVectors.push({ id, entries, lines, header, footer });
    }
    const embedder = options.embedder;
    if (!embedder) continue;
    const kbDirOfVectors = loaded.kb.dir;
    const indexText = read.text;
    loaders.push((into) => {
      const kbVectors = readKbVectors(kbDirOfVectors, indexText, embedder, { noLinks: options.noLinks });
      if (kbVectors.state !== "ready") return;
      const loadedVectors = kbVectors.loaded;
      for (const source of forVectors) {
        const withVectors = source.entries.flatMap((entry, ordinal) => {
          const vector = loadedVectors.vectors.get(entry.entryId);
          return vector ? [{ line: source.lines[ordinal], citation: entry.citation, vector }] : [];
        });
        // Every entry embedded, or the document stays on word match: a
        // partly embedded source would be ranked on some of its sections only.
        if (withVectors.length === source.entries.length) {
          into.set(source.id, { dimension: loadedVectors.dimension, header: source.header, footer: source.footer, entries: withVectors });
        }
      }
    });
  }
}
