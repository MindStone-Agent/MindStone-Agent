/**
 * Recall-usage log — the usage instrument for recall ranking parity (#36,
 * cross-substrate spec: mindstone-for-claude-code#63). One JSONL line per
 * ranked recall candidate so memory-vs-transcript pull and auto-vs-manual
 * behavior can be measured empirically. Logging is NOT weighting. Fail-open
 * by construction: a logging fault must never break recall, so the entry
 * point swallows all errors.
 *
 * Shared cross-substrate schema (per line):
 *   ts, path ("auto" | "manual"), query, source_type, source_path, chunk_id,
 *   similarity, rank, authority_factor, injected
 *
 * In this substrate `similarity` is the raw provider score, `rank` the final
 * post-ranking position, and `authority_factor` the composite SCRI re-rank
 * ratio (finalScore / providerScore) — the closest analogue of the reference
 * implementation's multiplicative factor in an additive-boost architecture
 * (null when the provider score is 0).
 *
 * Two paths log here. The AUTO path (per-turn recall, recall.ts) is
 * authority-re-ranked and logs authority_factor. The MANUAL path (the
 * pi-adapter's on-demand `memory search`, which queries the SAME memory
 * corpus) logs path:"manual" with authority_factor:null and stays
 * RAW-ranked — manual/CLI recall is deliberately unweighted (Clint's
 * 2026-06-10 ruling). Any future manual surface must follow the same rule.
 */
import { appendFileSync, existsSync, mkdirSync, renameSync } from "node:fs";
import { dirname, join } from "node:path";
import { runtimePathsFromEnv } from "../paths/runtime.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { agentDataDir, isUserAgentStore } from "../paths/agent.js";
import type { ScriRankedHit } from "./scri-ranking.js";
import type { MindStoneConfig } from "../config/index.js";

/** Automatic recall is on unless set to false (#106: on by default; absent means on). */
export function isAutoRecallEnabled(config: MindStoneConfig | undefined): boolean {
  return config?.memory?.autoRecall !== false;
}

const QUERY_CAP = 300;

export type RecallUsagePath = "auto" | "manual";

/**
 * The log holds the owner's queries, so it lives under `<dataDir>/logs`, not
 * in the memory folder that is indexed and recalled (#106).
 */
export function recallUsageLogPath(env: NodeJS.ProcessEnv = process.env): string {
  return recallUsageLogPathFor(runtimePathsFromEnv(env));
}

/** The log for these paths' agent (#391): `<dataDir>/logs` for the default store, the User agent's own `logs` folder for one. */
export function recallUsageLogPathFor(paths: MindStoneRuntimePaths): string {
  return join(agentDataDir(paths), "logs", "recall-usage.jsonl");
}

/** Where earlier versions wrote the log: moved out of the memory folder on first use. A User agent's store never had one. */
function legacyRecallUsageLogPath(paths: MindStoneRuntimePaths): string | undefined {
  return isUserAgentStore(paths) ? undefined : join(paths.memoryDir, "recall-usage.jsonl");
}

export function logRecallUsage(
  pathKind: RecallUsagePath,
  query: string,
  hits: ScriRankedHit[],
  injectedChunkIds: ReadonlySet<string>,
  paths: MindStoneRuntimePaths = runtimePathsFromEnv(),
): void {
  try {
    if (hits.length === 0) return;
    const ts = new Date().toISOString();
    const q = (query ?? "").slice(0, QUERY_CAP);
    const lines = hits.map((hit, index) => {
      const providerScore = typeof hit.metadata?.providerScore === "number" ? hit.metadata.providerScore : undefined;
      const authorityFactor =
        pathKind === "auto" && typeof providerScore === "number" && providerScore > 0
          ? hit.score / providerScore
          : null;
      return JSON.stringify({
        ts,
        path: pathKind,
        query: q,
        source_type: hit.kind,
        source_path: (typeof hit.metadata?.relativePath === "string" ? hit.metadata.relativePath : undefined) ?? hit.path ?? hit.id,
        chunk_id: hit.chunkId,
        similarity: providerScore ?? hit.score,
        rank: index + 1,
        authority_factor: authorityFactor,
        injected: injectedChunkIds.has(hit.chunkId),
      });
    });
    const logPath = recallUsageLogPathFor(paths);
    mkdirSync(dirname(logPath), { recursive: true });
    const legacy = legacyRecallUsageLogPath(paths);
    if (legacy && existsSync(legacy) && !existsSync(logPath)) renameSync(legacy, logPath);
    appendFileSync(logPath, `${lines.join("\n")}\n`);
  } catch {
    // Fail-open: usage logging must never break recall.
  }
}
