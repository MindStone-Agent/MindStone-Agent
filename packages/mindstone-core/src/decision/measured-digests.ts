/**
 * Measured decision-model digests (#199, #317; shared): which exact models (Ollama's digest from /api/tags, so the
 * weights, not the tag's name) a feature's labeled measurement passed on. A feature that defaults on, or marks a model
 * supported, only for a measured digest reads this one table and this one reader; none copies them.
 *
 * An entry names its feature, the Definition it was measured with, and the code values the measurement is bound to
 * (`parameters`: bands, thresholds, by name). It matches only when the feature, the digest (the full 64 hex), the group,
 * the Definition hash and every parameter equal the live ones, so a change to any of them needs a new measurement. Each
 * group passed (a probe set, or a part of one) carries its bar's counts and its two answer records (numbers only, under
 * scripts/measurements/<feature>/), which the feature's own rows re-read.
 *
 * Only a real measurement goes in the table: nothing outside this file (no setting, no environment variable) adds an
 * entry. It is empty: no feature reads it yet, and with no entry every feature's digest reads as not measured.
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

/** The measured table. Empty: no digest has an entry for any feature yet. */
export const MEASURED_DIGESTS: readonly MeasuredDigest[] = Object.freeze([]);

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
 * The entry that makes this digest measured for this feature and group, or undefined: the digest is the full 64 hex
 * and equal (not a prefix, not a tag's name), the entry's feature is the live one and it lists the group, and its
 * Definition hash and every parameter equal the live ones.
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

/**
 * For doctor, for one feature and one group: what a decision model's digest reading is against the table.
 *   measured       the digest matches an entry (measuredDigestFor);
 *   unsupported    the feature has entries, and this digest matches none of them;
 *   not_measured   the feature has no entry at all (so every digest reads this way while the table is empty);
 *   unreadable     the digest couldn't be read (the reason), or the entry is served remotely.
 */
export type MeasuredDigestStatus =
  | { state: "measured"; digest: string; entry: MeasuredDigest }
  | { state: "unsupported"; digest: string; measured: readonly string[] }
  | { state: "not_measured" }
  | { state: "unreadable"; reason: string };

export function measuredDigestStatus(reading: OllamaDigestReading | undefined, group: string, live: MeasuredDigestLive, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): MeasuredDigestStatus {
  const entries = measuredDigestsOf(live.feature, table);
  if (entries.length === 0) return { state: "not_measured" };
  if (!reading) return { state: "unreadable", reason: "the digest was not read" };
  if (!reading.ok) return { state: "unreadable", reason: reading.reason };
  if (reading.remote) return { state: "unreadable", reason: "Ollama serves the model remotely" };
  const entry = measuredDigestFor(reading.digest, group, live, table);
  if (entry) return { state: "measured", digest: reading.digest, entry };
  return { state: "unsupported", digest: reading.digest, measured: entries.map((e) => `${e.tag} ${e.digest.slice(0, 12)}`) };
}

/** Doctor's words for a status: the digest by its first 12 hex, and what is measured. No memory or chat text. */
export function measuredDigestStatusText(status: MeasuredDigestStatus, feature: string): string {
  switch (status.state) {
    case "measured":
      return `digest ${status.digest.slice(0, 12)} passed ${feature}'s measurement (${status.entry.tag}, measured ${status.entry.measured} at commit ${status.entry.commit.slice(0, 12)})`;
    case "unsupported":
      return `digest ${status.digest.slice(0, 12)} has not passed ${feature}'s measurement (measured: ${status.measured.join("; ")})`;
    case "not_measured":
      return `no decision model's digest has passed ${feature}'s measurement yet`;
    case "unreadable":
      return `the digest couldn't be read (${status.reason}), so it counts as not measured for ${feature}`;
  }
}
