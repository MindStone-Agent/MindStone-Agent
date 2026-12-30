/**
 * Measured decision-model digests (#199 part 1, shared): which exact models (Ollama's 64-hex digest from /api/tags, so
 * the weights, not the tag's name) a feature's labeled measurement passed on. A feature that defaults on, or marks a
 * model supported, only for a measured digest reads this one table and this one reader; none copies them.
 *
 * An entry names its feature, the Definition it was measured with, and the code values the measurement is bound to
 * (`parameters`: bands, thresholds, by name). It matches only when the feature, the digest, the group, the Definition
 * hash and every parameter equal the live ones, so a change to any of them needs a new measurement. Each group passed
 * (a probe set, or a part of one) carries its bar's counts and its two answer records (numbers only, under
 * scripts/measurements/<feature>/), which the feature's unit rows re-read.
 *
 * Only a real measurement goes in the table: nothing outside this file (no setting, no environment variable) adds an
 * entry. Features today: `experiential_weighting` (the automatic use check), measured on tev1's digest only.
 */
import { ollamaModelDigest, type OllamaDigestReading } from "./model.js";

export type MeasuredDigest = {
  /** The feature measured, for example "experiential_weighting". */
  feature: string;
  /** The tag measured, for people; the match is on `digest`. */
  tag: string;
  /** Ollama's model digest, 64 lowercase hex. */
  digest: string;
  definition: { name: string; version: number; hash: string };
  /** The code values the measurement is bound to, by name (each must equal the live value). */
  parameters: Readonly<Record<string, number>>;
  /** The commit the runs were made at, and the UTC date. */
  commit: string;
  measured: string;
  /** Per group passed: its bar's counts (first run) and its two answer records (paths from the repository root). */
  groups: Readonly<Record<string, { counts: Readonly<Record<string, number>>; records: readonly [string, string] }>>;
  /** The calibration records the parameters were chosen on (paths from the repository root), when any were. */
  calibration?: readonly string[];
};

/** What an entry is matched against: the feature, its live Definition hash and its live parameters. */
export type MeasuredDigestLive = { feature: string; hash: string; parameters: Readonly<Record<string, number>> };

const EW_RECORDS = "scripts/measurements/experiential-weighting";

/** The measured table. */
export const MEASURED_DIGESTS: readonly MeasuredDigest[] = Object.freeze([
  // The automatic use check on tev1 (#199 part 1): both groups passed the bar in two runs that agree case for case, at
  // the depended band the calibration rule chose (0.60) over both measured digests. nimble (6aa3fde96874) failed the
  // bar's no-false-use line in both groups and has no entry.
  Object.freeze({
    feature: "experiential_weighting",
    tag: "tev1:latest",
    digest: "7954dce22bc6c29c3b119656207681d12cb34434fed7caa086bfbc919bef0740",
    definition: Object.freeze({ name: "experiential_weighting", version: 1, hash: "bf9eb3d279fdf24ed58d804d9d720b30c129c9f9dd5acd571c40e2c47a720299" }),
    parameters: Object.freeze({ used: 0.8, depended: 0.6, echoThreshold: 0.8 }),
    commit: "030c0f265d76cb857869820269fab603c3bd67f3",
    measured: "2026-12-30",
    groups: Object.freeze({
      recall: Object.freeze({
        counts: Object.freeze({ falseUses: 0, notUses: 29, found: 10, goldUses: 13 }),
        records: Object.freeze([
          `${EW_RECORDS}/probe-sets-experiential-weighting-7954dce22bc6-bf9eb3d279fd-run1.json`,
          `${EW_RECORDS}/probe-sets-experiential-weighting-7954dce22bc6-bf9eb3d279fd-run2.json`,
        ] as const),
      }),
      search: Object.freeze({
        counts: Object.freeze({ falseUses: 0, notUses: 24, found: 11, goldUses: 14 }),
        records: Object.freeze([
          `${EW_RECORDS}/probe-sets-experiential-weighting-search-7954dce22bc6-bf9eb3d279fd-run1.json`,
          `${EW_RECORDS}/probe-sets-experiential-weighting-search-7954dce22bc6-bf9eb3d279fd-run2.json`,
        ] as const),
      }),
    }),
    calibration: Object.freeze([
      `${EW_RECORDS}/calibration-sets-experiential-weighting-7954dce22bc6-bf9eb3d279fd-run1.json`,
      `${EW_RECORDS}/calibration-sets-experiential-weighting-7954dce22bc6-bf9eb3d279fd-run2.json`,
      `${EW_RECORDS}/calibration-sets-experiential-weighting-6aa3fde96874-bf9eb3d279fd-run1.json`,
      `${EW_RECORDS}/calibration-sets-experiential-weighting-6aa3fde96874-bf9eb3d279fd-run2.json`,
    ]),
  }),
]);

const DIGEST = /^[0-9a-f]{64}$/;

const sameParameters = (a: Readonly<Record<string, number>> | undefined, b: Readonly<Record<string, number>>): boolean => {
  if (!a) return false;
  const keys = Object.keys(b);
  return Object.keys(a).length === keys.length && keys.every((key) => a[key] === b[key]);
};

/** A feature's entries. */
export function measuredDigestsOf(feature: string, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): readonly MeasuredDigest[] {
  return table.filter((entry) => entry?.feature === feature);
}

/**
 * The entry that makes this digest measured for this feature and group, or undefined: the digest is 64 hex and equal,
 * the entry's feature is the live one and it lists the group, and its Definition hash and every parameter equal the
 * live ones.
 */
export function measuredDigestFor(digest: string | undefined, group: string, live: MeasuredDigestLive, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): MeasuredDigest | undefined {
  if (typeof digest !== "string" || !DIGEST.test(digest)) return undefined;
  return table.find((entry) =>
    entry
    && entry.feature === live.feature
    && entry.digest === digest
    && Boolean(entry.groups?.[group])
    && entry.definition?.hash === live.hash
    && sameParameters(entry.parameters, live.parameters));
}

/** Reads a model's digest from its Ollama (/api/tags; /api/show carries none): the one digest reader features share. */
export function readModelDigest(target: { baseUrl: string; model: string }, options: { timeoutMs?: number; fetchImpl?: typeof fetch } = {}): Promise<OllamaDigestReading> {
  return ollamaModelDigest({ baseUrl: target.baseUrl, model: target.model, timeoutMs: options.timeoutMs ?? 3_000, ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}) });
}
