/**
 * Which decision models implicit learning runs on (#317): only a model whose digest (Ollama's, from /api/tags, so the
 * weights and not the tag's name) passed the learning measurement, as the shared measured-digest table records it
 * (decision/measured-digests.ts; one table and one reader, no copy). The support rule: on the labeled dev set the
 * merge gate holds, and on the held-out set no line of the bar is worse than the wording it replaced and nothing leaks
 * on the safety lines (conversation-only, nothing, quoted). So an entry counts only when it lists both groups, and it
 * is matched on the held-out group.
 *
 * Kept apart from learning.ts on purpose: learning.ts holds the Definition's bands, and a measurement record replayed
 * from a run's log (scripts/probe-decision.mjs --from-log) requires that file to be the same as at the run's commit.
 */
import {
  MEASURED_DIGESTS,
  measuredDigestStatus,
  readModelDigest,
  type MeasuredDigest,
  type MeasuredDigestLive,
  type MeasuredDigestStatus,
} from "../decision/measured-digests.js";
import type { OllamaDigestReading } from "../decision/model.js";
import { MEMORY_DECISION_DEFINITION } from "./learning.js";

/** The feature's name in the measured-digest table. */
export const LEARNING_MEASURED_FEATURE = "implicit_learning";
/** The group an entry is matched on (the held-out set); the dev group must be listed too. */
export const LEARNING_MEASURED_GROUP = "heldout";
/** How long a digest's status is trusted before it is read again (a re-pull can change the digest under the same tag). */
export const LEARNING_DIGEST_RECHECK_MS = 30 * 60_000;

/** What an entry is matched against: the live Definition's hash and every band it reads, by name. */
export function learningMeasuredLive(): MeasuredDigestLive {
  return {
    feature: LEARNING_MEASURED_FEATURE,
    hash: MEMORY_DECISION_DEFINITION.hash,
    parameters: Object.fromEntries(MEMORY_DECISION_DEFINITION.questions.map((q) => [`${q.id}.abstainBelow`, q.abstainBelow])),
  };
}

/**
 * A digest reading against the table, for learning: `measured` only when the entry matches on the held-out group and
 * also lists the dev group; an entry without the dev group reads as unsupported. Every other state is what
 * measuredDigestStatus says (unsupported, not measured, unreadable).
 */
export function learningDigestStatusOf(reading: OllamaDigestReading | undefined, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): MeasuredDigestStatus {
  const status = measuredDigestStatus(reading, LEARNING_MEASURED_GROUP, learningMeasuredLive(), table);
  if (status.state === "measured" && !status.entry.groups?.dev) {
    return { state: "unsupported", digest: status.digest, measured: learningMeasuredModels(table) };
  }
  return status;
}

/** Reads the model's digest (the shared reader) and returns its status for learning. */
export async function learningDigestStatus(target: { baseUrl: string; model: string }, options: { timeoutMs?: number; fetchImpl?: typeof fetch; table?: readonly MeasuredDigest[] } = {}): Promise<MeasuredDigestStatus> {
  const reading = await readModelDigest(target, { ...(options.timeoutMs !== undefined ? { timeoutMs: options.timeoutMs } : {}), ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}) });
  return learningDigestStatusOf(reading, options.table);
}

/** The models learning is measured on, for people: "nimble:latest 6aa3fde96874", one per entry listing both groups. */
export function learningMeasuredModels(table: readonly MeasuredDigest[] = MEASURED_DIGESTS): string[] {
  const live = learningMeasuredLive();
  return table
    .filter((e) => e?.feature === live.feature && e.definition?.hash === live.hash && e.groups?.dev && e.groups?.[LEARNING_MEASURED_GROUP]
      && Object.keys(e.parameters ?? {}).length === Object.keys(live.parameters).length
      && Object.entries(live.parameters).every(([name, value]) => e.parameters?.[name] === value))
    .map((e) => `${e.tag} ${e.digest.slice(0, 12)}`);
}

/** The first measured model's tag ("nimble:latest"), for a fix that names one; undefined when none is measured. */
export function learningSuggestedModel(table: readonly MeasuredDigest[] = MEASURED_DIGESTS): string | undefined {
  return learningMeasuredModels(table)[0]?.split(" ")[0];
}
