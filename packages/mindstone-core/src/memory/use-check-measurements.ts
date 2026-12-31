/**
 * The automatic use check's view of the shared measured-digest table (#199 part 1): its feature name, its groups and the
 * code values its measurements are bound to. The table and the digest reader live in decision/measured-digests.ts,
 * which other features (implicit learning, #317) read the same way.
 *
 * The groups: `recall` (scripts/probe-sets/experiential-weighting.json: memories auto-recall injected, and memories the
 * agent read) and `search` (scripts/probe-sets/experiential-weighting-search.json: snippets the agent's memory search
 * showed). A digest measured only for `recall` is asked about injected and read memories, not search hits. The
 * parameters: the `used` and `depended` bands and the echo threshold.
 */
import { MEASURED_DIGESTS, measuredDigestFor, measuredDigestsOf, type MeasuredDigest } from "../decision/measured-digests.js";

/** The use check's feature name in the shared table. */
export const USE_CHECK_FEATURE = "experiential_weighting";

export type UseCheckGroup = "recall" | "search";

/** The live values a use-check entry is bound to. */
export type UseCheckLive = { hash: string; bands: { used: number; depended: number }; echoThreshold: number };

/** The parameters an entry records for these live values. */
export function useCheckParameters(live: UseCheckLive): Record<string, number> {
  return { used: live.bands.used, depended: live.bands.depended, echoThreshold: live.echoThreshold };
}

/** The use check's entries in a table (the shared one by default). */
export function useCheckMeasurements(table: readonly MeasuredDigest[] = MEASURED_DIGESTS): readonly MeasuredDigest[] {
  return measuredDigestsOf(USE_CHECK_FEATURE, table);
}

/** The entry that makes this digest measured for the use check and this group, or undefined (measuredDigestFor). */
export function useCheckDigestPassed(digest: string | undefined, group: UseCheckGroup, live: UseCheckLive, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): MeasuredDigest | undefined {
  return measuredDigestFor(digest, group, { feature: USE_CHECK_FEATURE, hash: live.hash, parameters: useCheckParameters(live) }, table);
}
