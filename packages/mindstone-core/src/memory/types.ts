export type MemoryKind = "identity" | "journal" | "doc" | "wiki" | "transcript" | "checkpoint" | "log" | "index" | "kb" | "custom";

export type MemoryDocument = {
  id: string;
  kind: MemoryKind;
  text: string;
  path?: string;
  title?: string;
  timestamp?: string;
  metadata?: Record<string, unknown>;
};

export type MemoryChunk = MemoryDocument & {
  chunkId: string;
  sourceId: string;
  ordinal: number;
};

export type MemoryHit = MemoryChunk & {
  score: number;
  distance?: number;
};

export type MemoryQuery = {
  text: string;
  limit?: number;
  agentId?: string;
  filters?: Record<string, unknown>;
  /** Recall scope (App Engine / Agent Mesh). Providers that store scoped chunks apply it before ranking (#62). */
  scope?: Record<string, string>;
  /**
   * Leave out the owner's chat transcripts (unscoped transcript chunks): set for
   * any turn that isn't the owner's, such as a tenant's App Engine run, whatever
   * its scope holds (#106 review).
   */
  excludeOwnerTranscripts?: boolean;
  /** On-demand search filters (#120, the memory search tool). Auto-recall never sets them. */
  search?: MemorySearchFilter;
};

/**
 * What the memory search tool narrows a search to (#120). A provider applies
 * what it can before ranking; the tool checks every hit again afterwards.
 */
export type MemorySearchFilter = {
  /** Only these record kinds. An empty list matches nothing. */
  kinds?: readonly MemoryKind[];
  /** ISO instants: records dated at or after `since` and before `until`. A record with no stored date is kept for the caller to date. */
  since?: string;
  until?: string;
  /** No query text: every record that passes the filters is a candidate, newest first. */
  browse?: boolean;
};

export type MemoryRecallConfig = {
  maxResults?: number;
  maxPromptTokens?: number;
  minScore?: number;
  dedupAgainstActiveContext?: boolean;
  maxActiveEntriesForDedup?: number;
};

export type MemoryRecallRejectedHit = {
  id: string;
  chunkId: string;
  reason: string;
};

export type MemoryRecallResult = {
  query: string;
  hits: MemoryHit[];
  promptText?: string;
  promptTokens: number;
  diagnostics?: {
    rawHitCount: number;
    rankedHitCount: number;
    selectedHitCount: number;
    rejected: MemoryRecallRejectedHit[];
  };
};

export interface MemoryRecallProvider {
  id: string;
  search(query: MemoryQuery): Promise<MemoryHit[]> | MemoryHit[];
}
