/**
 * The automatic use check's measured decision models (#199 part 1): the digests on which it defaults on.
 *
 * A digest is listed only after the labeled probe sets passed every line of their bar (0 false uses, 0 errors, at least
 * half the gold uses found) twice, case for case, on that digest, with the Definition, the bands and the echo
 * threshold the code runs now. Each entry names its two answer records per group (numbers only, under
 * scripts/measurements/experiential-weighting/); a unit row re-reads them with the live code and fails when an entry
 * and its records, the sets or the Definition stop agreeing. A digest is Ollama's 64-hex model digest from /api/tags,
 * so the match is on the weights, not on the tag's name.
 *
 * The groups: `recall` (scripts/probe-sets/experiential-weighting.json: memories auto-recall injected, and memories
 * the agent read) and `search` (scripts/probe-sets/experiential-weighting-search.json: snippets the agent's memory
 * search showed). A digest that passed only `recall` is asked about injected and read memories, not search hits.
 */

export type UseCheckGroup = "recall" | "search";

export type UseCheckMeasurement = {
  /** The tag measured, for people; the match is on `digest`. */
  tag: string;
  /** Ollama's model digest, 64 lowercase hex. */
  digest: string;
  definition: { name: string; version: number; hash: string };
  bands: { used: number; depended: number };
  echoThreshold: number;
  /** The commit the runs were made at, and the UTC date. */
  commit: string;
  measured: string;
  /** Per group passed: the counts of the first run and its two records (paths from the repository root). */
  groups: Partial<Record<UseCheckGroup, { falseUses: number; notUses: number; found: number; goldUses: number; records: [string, string] }>>;
};

/**
 * The measured table. Empty until a digest passes. Only a real measurement goes in it: nothing outside this file
 * (no setting, no environment variable) adds an entry.
 */
export const USE_CHECK_MEASURED: readonly UseCheckMeasurement[] = Object.freeze([]);

const DIGEST = /^[0-9a-f]{64}$/;

/**
 * The entry that makes this digest measured for this group, or undefined: the digest is 64 hex and equal, the
 * entry lists the group, and its Definition hash, bands and echo threshold equal the live ones.
 */
export function useCheckDigestPassed(
  digest: string | undefined,
  group: UseCheckGroup,
  live: { hash: string; bands: { used: number; depended: number }; echoThreshold: number },
  table: readonly UseCheckMeasurement[] = USE_CHECK_MEASURED,
): UseCheckMeasurement | undefined {
  if (typeof digest !== "string" || !DIGEST.test(digest)) return undefined;
  return table.find((entry) =>
    entry
    && entry.digest === digest
    && Boolean(entry.groups?.[group])
    && entry.definition?.hash === live.hash
    && entry.bands?.used === live.bands.used
    && entry.bands?.depended === live.bands.depended
    && entry.echoThreshold === live.echoThreshold);
}
