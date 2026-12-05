import type { MindStoneKbExternalSource } from "./sources.js";

export type MindStoneKnowledgebaseCatalog = {
  name?: string;
  version?: string;
  description?: string;
  /** External source declarations (issue #23) — operator-authored, parsed by sources.ts. */
  externalSources?: unknown;
};

export type MindStoneKnowledgebase = {
  id: string;
  dir: string;
  name: string;
  version?: string;
  description?: string;
  sourcesDir: string;
  indexPath: string;
  /** Parsed external sources (issue #23): folder trees and ingest-time-fetched URLs. */
  externalSources: MindStoneKbExternalSource[];
};

/** One indexed section of one source document. Citations always survive ingest. */
export type MindStoneKbIndexEntry = {
  /** Stable id: <relative-source-path>#<section-slug or 0-based ordinal>; for a part of an uploaded document, <relative-source-path>#part-<n>. */
  entryId: string;
  sourceId: string;
  /** Source path relative to the KB's sources dir. */
  sourcePath: string;
  sourceTitle?: string;
  /**
   * An uploaded document's original file name (#279): what its citations and
   * recall text show instead of its generated path.
   */
  displayName?: string;
  /**
   * Set on an entry that is one part of an uploaded document (#279): its
   * place among the document's parts, counted from 1, and how many parts the
   * document has. Such an entry's `text` is shown whole by recall.
   */
  part?: number;
  parts?: number;
  /** Heading of the section this entry covers, when the source has headings. */
  section?: string;
  /** Human-readable citation, e.g. "guides/setup.md § Install". */
  citation: string;
  /** Deterministic extractive summary (first paragraph, truncated) — never model-generated. */
  summary: string;
  text: string;
  sourceMtimeMs: number;
  /** Provenance for external sources (issue #23): absolute file path or URL. */
  origin?: string;
  /** Operator-declared sensitivity label inherited from the source declaration. */
  sensitivity?: string;
  /** Fetch timestamp for url sources — drives refreshMs staleness. */
  fetchedAt?: string;
};

/**
 * What an index left out because the KB went past its limit of entries
 * (#279): each uploaded document that is not in it whole, with how many of
 * its parts are. Absent when everything is indexed.
 */
export type MindStoneKbIndexPartial = {
  maxParts: number;
  documents: Array<{ sourcePath: string; title: string; parts: number; indexedParts: number }>;
};

export type MindStoneKbIndex = {
  kbId: string;
  ingestedAt?: string;
  entries: MindStoneKbIndexEntry[];
  partial?: MindStoneKbIndexPartial;
};

export type MindStoneKbSourceStatus = {
  sourceId: string;
  sourcePath: string;
  state: "indexed" | "stale" | "unindexed" | "missing";
  entryCount: number;
};

/**
 * The KB's embedded vectors (#125 §5). ready: recall ranks this KB by meaning.
 * missing, stale or unused: recall uses word match for it; `reason` says why.
 */
export type MindStoneKbVectorsStatus = {
  state: "ready" | "missing" | "stale" | "unused";
  reason?: string;
  provider?: string;
  model?: string;
  dimension?: number;
  count?: number;
  /**
   * Stale after a model switch, and the gateway has tried to embed it again
   * (#158): failures that counted, when it tries next, or that it gave up.
   */
  reembed?: { failures: number; nextAttemptAt?: string; gaveUp?: true; reason?: string };
};

export type MindStoneKbStatus = {
  kbId: string;
  dir: string;
  indexed: boolean;
  ingestedAt?: string;
  entryCount: number;
  sourceCount: number;
  staleCount: number;
  sources: MindStoneKbSourceStatus[];
  vectors: MindStoneKbVectorsStatus;
  /** Uploaded documents the index does not hold whole (#279); absent when it holds everything. */
  partial?: MindStoneKbIndexPartial;
};

export type MindStoneKbSearchHit = {
  entry: MindStoneKbIndexEntry;
  score: number;
};

export type MindStoneKnowledgebaseSummary = {
  id: string;
  name: string;
  version?: string;
  description?: string;
  dir: string;
  indexed: boolean;
  entryCount: number;
  sourceCount: number;
  error?: string;
};
