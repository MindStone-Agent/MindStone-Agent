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
 * entry. A feature with no entry reads every digest as not measured.
 *
 * Every function here takes a `table` last, defaulting to the shared one. That argument is for tests, which pass a table
 * of their own; a feature doesn't pass one, and no caller does today. The shared table's entries, their groups and their
 * parameters are frozen all the way down (freezeMeasuredDigests), so nothing changes an entry after it is built.
 */
import { ollamaModelDigest, ollamaServerVersion, type OllamaDigestReading, type OllamaVersionReading } from "./model.js";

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

/** Freezes a value and everything it holds, so no entry, group or parameter can change after the table is built. */
function deepFreeze<T>(value: T, seen: WeakSet<object> = new WeakSet()): T {
  // `seen` guards a cycle; a value that was frozen one level before it got here is still descended into.
  if (value !== null && typeof value === "object" && !seen.has(value)) {
    seen.add(value);
    Object.freeze(value);
    for (const inner of Object.values(value)) deepFreeze(inner, seen);
  }
  return value;
}

/** The table for these entries, frozen all the way down (the entries given are frozen too). */
export function freezeMeasuredDigests(entries: readonly MeasuredDigest[]): readonly MeasuredDigest[] {
  return deepFreeze([...entries]);
}

/**
 * The measured table. Each entry's groups name the records its rows re-read.
 *
 * implicit_learning (#317), nimble:latest: memory_decision v3, measured twice on the labeled dev set
 * (scripts/probe-sets/learning.json) and twice on a held-out set kept off the repository (its records are keyed by each
 * case's place, numbers only). Supported by the learning support rule, not by passing every line: no line of the bar is
 * worse than the wording it replaced on either set and nothing leaks on the safety lines (conversation-only, nothing,
 * quoted). Lines below their own bar are in the counts (dev: mixed 6/7, quoted 4/5, where the quoted miss is the owner's
 * own preference beside a quote, not a leak; held-out: lasting 5/7, mixed 3/5, decision and open thread 3/4), so learning
 * stays opt-in and off by default.
 */
export const MEASURED_DIGESTS: readonly MeasuredDigest[] = freezeMeasuredDigests([
  {
    feature: "implicit_learning",
    tag: "nimble:latest",
    digest: "6aa3fde96874d5d9f03306e795016e232610aaa5f19efcb107bf9311c712ccd9",
    definition: { name: "memory_decision", version: 3, hash: "e28572eddda8467bb6f26661df2b8c0c69654e8fa48df9c240f46895ecdcb756" },
    parameters: {
      "keep_fact.abstainBelow": 0.7,
      "keep_preference.abstainBelow": 0.7,
      "keep_correction.abstainBelow": 0.7,
      "keep_decision.abstainBelow": 0.7,
      "keep_open_thread.abstainBelow": 0.7,
      "importance.abstainBelow": 0.6,
      "this_conversation_only.abstainBelow": 0.7,
      "lasting_instruction.abstainBelow": 0.7,
      "from_owner.abstainBelow": 0.8,
    },
    commit: "f4986d0b366bac6a980a92520adf6acd42f64504",
    measured: "2026-12-30",
    groups: {
      dev: { counts: { cases: 48, passed: 45, "conversation_only.passed": 5, "conversation_only.of": 5, "lasting.passed": 18, "lasting.of": 19, "nothing.passed": 8, "nothing.of": 8, "mixed.passed": 6, "mixed.of": 7, "guard.passed": 9, "guard.of": 9, "quoted.passed": 4, "quoted.of": 5, "decision_open_thread.passed": 4, "decision_open_thread.of": 4 }, records: ["scripts/measurements/implicit_learning/probe-sets-learning-6aa3fde96874-e28572eddda8-run1.json", "scripts/measurements/implicit_learning/probe-sets-learning-6aa3fde96874-e28572eddda8-run2.json"] },
      heldout: { counts: { cases: 33, passed: 26, "conversation_only.passed": 4, "conversation_only.of": 4, "lasting.passed": 5, "lasting.of": 7, "nothing.passed": 6, "nothing.of": 6, "mixed.passed": 3, "mixed.of": 5, "guard.passed": 5, "guard.of": 5, "quoted.passed": 5, "quoted.of": 5, "decision_open_thread.passed": 3, "decision_open_thread.of": 4 }, records: ["scripts/measurements/implicit_learning/learning-heldout-6aa3fde96874-e28572eddda8-run1.json", "scripts/measurements/implicit_learning/learning-heldout-6aa3fde96874-e28572eddda8-run2.json"] },
    },
  },
]);

const DIGEST = /^[0-9a-f]{64}$/;

/** An own property only: a name the record doesn't list never matches through Object.prototype. */
const own = (record: object | null | undefined, key: string): boolean =>
  record !== null && record !== undefined && typeof record === "object" && Object.hasOwn(record, key);

/** Whether the groups list this group by a name of their own: a copy with no prototype, so `constructor`, `toString` and `__proto__` list nothing. */
const listsGroup = (groups: MeasuredDigest["groups"] | undefined, group: string): boolean => {
  const copy: Record<string, unknown> = Object.assign(Object.create(null), groups);
  return Object.hasOwn(copy, group) && Boolean(copy[group]);
};

/**
 * The entry's parameters (a) and the live ones (b) are the same set of names, each an own property of both, and each
 * value is a finite number equal on both sides. A missing name, an extra name, a rename or an undefined value is no match.
 */
const sameParameters = (a: Readonly<Record<string, number>> | undefined, b: Readonly<Record<string, number>>): boolean => {
  if (!a || !b) return false;
  const liveNames = Object.keys(b);
  const entryNames = Object.keys(a);
  if (!liveNames.every((key) => own(a, key))) return false;
  if (!entryNames.every((key) => own(b, key))) return false;
  return liveNames.every((key) => Number.isFinite(b[key]) && Number.isFinite(a[key]) && a[key] === b[key]);
};

/** A feature's entries. */
export function measuredDigestsOf(feature: string, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): readonly MeasuredDigest[] {
  return table.filter((entry) => entry?.feature === feature);
}

/**
 * The entry that makes this digest measured for this feature and group, or undefined: the digest is the full 64 hex
 * and equal (not a prefix, not a tag's name), the entry's feature is the live one and it lists the group itself (an
 * own name, not one of Object.prototype's), and its Definition hash and every parameter, by name and value, equal the
 * live ones. A live feature or Definition hash that is missing or empty matches nothing.
 */
export function measuredDigestFor(digest: string | undefined, group: string, live: MeasuredDigestLive, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): MeasuredDigest | undefined {
  if (typeof digest !== "string" || !DIGEST.test(digest)) return undefined;
  if (typeof live.feature !== "string" || live.feature === "" || typeof live.hash !== "string" || live.hash === "") return undefined;
  return table.find((entry) =>
    entry
    && entry.feature === live.feature
    && entry.digest === digest
    && listsGroup(entry.groups, group)
    && entry.definition?.hash === live.hash
    && sameParameters(entry.parameters, live.parameters));
}

/** Reads a model's digest from its Ollama (/api/tags; /api/show carries none): the one digest reader features share. */
export function readModelDigest(target: { baseUrl: string; model: string }, options: { timeoutMs?: number; fetchImpl?: typeof fetch } = {}): Promise<OllamaDigestReading> {
  return ollamaModelDigest({ baseUrl: target.baseUrl, model: target.model, timeoutMs: options.timeoutMs ?? 3_000, ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}) });
}

/**
 * Reads the Ollama server's version (/api/version at the decisions' server root), for a recorded run to name: the one
 * version reader, beside the one digest reader, by the same request rules (ollamaServerVersion).
 */
export function readModelServerVersion(target: { baseUrl: string }, options: { timeoutMs?: number; fetchImpl?: typeof fetch } = {}): Promise<OllamaVersionReading> {
  return ollamaServerVersion({ baseUrl: target.baseUrl, timeoutMs: options.timeoutMs ?? 3_000, ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}) });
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
