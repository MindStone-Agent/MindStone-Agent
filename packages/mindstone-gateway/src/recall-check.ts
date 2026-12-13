/**
 * The recall check on the gateway (#317 PR C): the hook planMindStoneRoute hands auto-recall, so the decision
 * model can leave out of an owner's prompt the recalled memories it is sure are not relevant to the message.
 *
 * - Which turns: the owner's own (audience owner), not a delegated child's (its message is the asking agent's),
 *   with auto-recall on, `memory.recallCheck.enabled` true and a decision model set (core's recallCheckSettings).
 *   Otherwise there is no hook, and recall is exactly as before. A tenant's or a Console user's turn is never
 *   checked: their message is not the owner's.
 * - Only auto-recall: the agent's own `mindstone_memory_search` results (memory-tools.ts) are what it asked
 *   for, and are never filtered.
 * - Each candidate is one decision through the gateway's DecisionModelGate, counted in the usage ledger under
 *   `recall_relevance`. A model not validated yet is warmed (its probe starts in the background) and that turn's
 *   recall is unfiltered: the reply never waits for a probe. A refusal held by the gate, or by the config, asks
 *   nothing and keeps everything.
 */
import {
  ClassificationCallRefusedError,
  currentClassificationScope,
  RECALL_RELEVANCE_DEFINITIONS,
  checkRecallRelevance,
  recallCheckFraming,
  emptyRecallCheckSummary,
  recallCheckSettings,
  quotableOwnerText,
  redactSecrets,
  withUsagePurpose,
  type MemoryRecallCheck,
  type MindStoneConfig,
} from "@mindstone-agent/core";
import type { DecisionModelGate } from "./decision-model.js";
import { AGENT_SAVE_STAND_INS } from "./agent-saves.js";

/**
 * The owner's own typed words in the message, as the decision model reads them: quoted excerpts (`>` lines), the
 * Console's attached-file block and the gateway's image and file notes taken out (#349's quotableOwnerText, with
 * the agent saves' stand-ins), so a file's or a quote's text can't steer the answers and a long attachment can't
 * push the typed question past the cut. Undefined, with the reason, when there is nothing to ask with: a file block
 * that can't be told apart from the typed text, or no typed words at all.
 */
export function recallCheckOwnerText(message: string): { text: string } | { skip: "file_context_unparsed" | "no_typed_text" } {
  const quotable = quotableOwnerText(message, { standIns: AGENT_SAVE_STAND_INS });
  if (!quotable.ok) return { skip: "file_context_unparsed" };
  const text = quotable.text.replace(/\n{3,}/g, "\n\n").trim();
  return text ? { text } : { skip: "no_typed_text" };
}

export type RecallCheckGate = Pick<DecisionModelGate, "refusal" | "validated" | "warm" | "decide">;

/** The recall check for this turn, or undefined (off, or not an owner's own turn): recall unchanged. */
export function recallCheckForTurn(
  input: { config: MindStoneConfig | undefined; audience: string; delegateChild: boolean },
  deps: { gate: RecallCheckGate; budgetMs?: number; now?: () => number },
): MemoryRecallCheck | undefined {
  // The owner's own turn, or a User agent's own owner on its own store (#391).
  if ((input.audience !== "owner" && input.audience !== "agent_owner") || input.delegateChild) return undefined;
  const settings = recallCheckSettings(input.config);
  // The framing's own Definition (memory.recallCheck.framing; "direct" by default).
  const definition = RECALL_RELEVANCE_DEFINITIONS[recallCheckFraming(input.config)];
  if (settings.refused) {
    const reason = redactSecrets(`the decision model ${settings.decisionModel ?? ""} is refused: ${settings.refused.reason}`).slice(0, 300);
    return async ({ candidates }) => ({ drop: new Set(), summary: emptyRecallCheckSummary("refused", candidates.length, { reason, ...(settings.decisionModel ? { model: settings.decisionModel } : {}) }, definition) });
  }
  if (!settings.on || !settings.decision) return undefined;
  const target = settings.decision;
  return async ({ query, candidates }) => {
    const held = deps.gate.refusal(target);
    if (held) return { drop: new Set(), summary: emptyRecallCheckSummary("refused", candidates.length, { model: target.name, reason: redactSecrets(held.reason).slice(0, 300) }, definition) };
    if (!deps.gate.validated(target)) {
      deps.gate.warm(target);
      return { drop: new Set(), summary: emptyRecallCheckSummary("not_ready", candidates.length, { model: target.name, reason: "the decision model is not validated yet (its probe runs in the background); recall is unfiltered this turn" }, definition) };
    }
    const owner = recallCheckOwnerText(query);
    if ("skip" in owner) {
      const why = owner.skip === "file_context_unparsed"
        ? "file_context_unparsed: the attached-file block can't be told apart from the typed words; recall is unfiltered this turn"
        : "no_typed_text: the message has no typed words of the owner's own (only quotes, attachments or notes); recall is unfiltered this turn";
      return { drop: new Set(), summary: emptyRecallCheckSummary("skipped", candidates.length, { model: target.name, reason: why }, definition) };
    }
    const result = await checkRecallRelevance({
      ownerMessage: owner.text,
      candidates,
      model: target.model,
      definition,
      ...(deps.budgetMs !== undefined ? { budgetMs: deps.budgetMs } : {}),
      ...(deps.now ? { now: deps.now } : {}),
      decide: ({ state, startBy, deadline, onSend }) =>
        withUsagePurpose("recall_relevance", () => deps.gate.decide({ target, definition, state, startBy, deadline, onSend })).catch((error: unknown) => {
          // Data classification (#324 PR 3): the decision model isn't cleared for this turn's data. The check
          // fails open (that memory is kept), and the refusal is cleared from the turn's scope so the turn's
          // own reply isn't reported as refused because of it (as turn-images does for the vision model).
          if (error instanceof ClassificationCallRefusedError) {
            const scope = currentClassificationScope();
            if (scope && scope.refused === error.refusal) scope.refused = undefined;
          }
          throw error;
        }),
    });
    return { drop: result.drop, summary: { ...result.summary, model: target.name } };
  };
}

/** The per-turn event's one line: counts only. */
export function recallCheckEventText(summary: { outcome: string; candidates: number; dropped: number; keptUncertain: number; timedOut: number; errors: number; keptByFloor?: number; keptProtected?: number; reason?: string }): string {
  const base = summary.outcome === "all_no_kept"
    ? `Recall check: the decision model said no to every one of the ${summary.keptByFloor ?? 0} memories it answered, so none was left out (the floor).`
    : summary.outcome === "skipped"
    ? `Recall check: skipped (${/file_context_unparsed/.test(summary.reason ?? "") ? "an attached-file block that can't be told apart from the typed words" : "no typed words of the owner's own to ask with"}), so all ${summary.candidates} recalled memories were kept.`
    : summary.outcome === "checked"
    ? `Recall check: ${summary.dropped} of ${summary.candidates} recalled memories left out as not relevant${summary.keptUncertain ? `, ${summary.keptUncertain} kept as uncertain` : ""}${summary.timedOut ? `, ${summary.timedOut} kept unanswered at the time budget` : ""}${summary.errors ? `, ${summary.errors} kept after an error` : ""}${summary.keptProtected ? `, ${summary.keptProtected} critical or invariant kept unasked` : ""}.`
    : summary.outcome === "not_ready"
      ? `Recall check: the decision model is not validated yet, so all ${summary.candidates} recalled memories were kept.`
      : summary.outcome === "refused"
        ? `Recall check: the decision model is refused, so all ${summary.candidates} recalled memories were kept (see doctor).`
        : `Recall check: failed, so all ${summary.candidates} recalled memories were kept.`;
  return `${base} The decision model is not calibrated.`;
}
