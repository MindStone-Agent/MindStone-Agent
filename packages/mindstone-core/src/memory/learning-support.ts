/**
 * Which decision models implicit learning runs on (#317): only a model whose digest (Ollama's, from /api/tags, so the
 * weights and not the tag's name) passed the learning measurement, as the shared measured-digest table records it
 * (decision/measured-digests.ts; one table and one reader, no copy). The support rule: on the labeled dev set and on
 * the held-out set, no line of the bar is worse than the wording it replaced, and nothing leaks on the safety lines
 * (conversation-only, nothing, quoted). So an entry counts only when it lists both groups, and it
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

/** An Ollama model name as Ollama resolves it: lowercase, with ":latest" when it names no tag. */
const ollamaTag = (name: string): string => {
  const lower = name.trim().toLowerCase();
  return lower.includes(":") ? lower : `${lower}:latest`;
};

/**
 * The fix for a decision model learning doesn't run on, in one place for doctor and the skip event. The measured model
 * is named on the configured model's provider, with the digest it was measured at, since the name alone doesn't make a
 * model supported. When the configured model already names the measured tag (provider/nimble:latest) on another digest,
 * setting it again changes nothing, and pulling the tag fetches its newest weights, not the measured ones: the fix
 * then names the digest it has and the measured one, and says learning stays off on it until that digest is measured;
 * or, when its digest couldn't be read, says so, and that each turn is skipped until it reads as the measured one.
 * Undefined when no model is measured for learning. `sameTag` says which of the two it is.
 */
export function learningUnsupportedFix(
  decision: { providerId: string; model: string },
  status: MeasuredDigestStatus,
  table: readonly MeasuredDigest[] = MEASURED_DIGESTS,
): { text: string; sameTag: boolean } | undefined {
  const first = learningMeasuredModels(table)[0];
  if (!first) return undefined;
  const [tag, measured12] = first.split(" ");
  if (!tag || !measured12) return undefined;
  const name = `${decision.providerId}/${decision.model}`;
  if (ollamaTag(decision.model) === ollamaTag(tag)) {
    // Its digest when it was read (unsupported). Unread (a failed read, a model the server doesn't list, or one served
    // remotely), it may still be the measured one: the turn is skipped, and learning runs once it reads as measured.
    const has = status.state === "unsupported" ? status.digest.slice(0, 12) : undefined;
    if (has === undefined) {
      return {
        sameTag: true,
        text: `${name} already names ${tag}, but its digest couldn't be read, so learning skips each turn until it reads as the measured one (${measured12}); setting the same model again changes nothing`,
      };
    }
    return {
      sameTag: true,
      text: `${name} already names ${tag}, but its digest ${has} isn't the measured one (${measured12}), so learning stays off on it until that digest is measured; setting the same model again changes nothing`,
    };
  }
  return {
    sameTag: false,
    text: `set routing.backgroundDecisionModel to ${decision.providerId}/${tag} (measured at digest ${measured12}; learning runs on it only when the server's ${tag} has that digest)`,
  };
}
