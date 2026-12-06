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
  RECALL_RELEVANCE_DEFINITION,
  checkRecallRelevance,
  emptyRecallCheckSummary,
  recallCheckSettings,
  redactSecrets,
  withUsagePurpose,
  type MemoryRecallCheck,
  type MindStoneConfig,
} from "@mindstone-agent/core";
import type { DecisionModelGate } from "./decision-model.js";

export type RecallCheckGate = Pick<DecisionModelGate, "refusal" | "validated" | "warm" | "decide">;

/** The recall check for this turn, or undefined (off, or not an owner's own turn): recall unchanged. */
export function recallCheckForTurn(
  input: { config: MindStoneConfig | undefined; audience: string; delegateChild: boolean },
  deps: { gate: RecallCheckGate; budgetMs?: number; now?: () => number },
): MemoryRecallCheck | undefined {
  if (input.audience !== "owner" || input.delegateChild) return undefined;
  const settings = recallCheckSettings(input.config);
  if (settings.refused) {
    const reason = redactSecrets(`the decision model ${settings.decisionModel ?? ""} is refused: ${settings.refused.reason}`).slice(0, 300);
    return async ({ candidates }) => ({ drop: new Set(), summary: emptyRecallCheckSummary("refused", candidates.length, { reason, ...(settings.decisionModel ? { model: settings.decisionModel } : {}) }) });
  }
  if (!settings.on || !settings.decision) return undefined;
  const target = settings.decision;
  return async ({ query, candidates }) => {
    const held = deps.gate.refusal(target);
    if (held) return { drop: new Set(), summary: emptyRecallCheckSummary("refused", candidates.length, { model: target.name, reason: redactSecrets(held.reason).slice(0, 300) }) };
    if (!deps.gate.validated(target)) {
      deps.gate.warm(target);
      return { drop: new Set(), summary: emptyRecallCheckSummary("not_ready", candidates.length, { model: target.name, reason: "the decision model is not validated yet (its probe runs in the background); recall is unfiltered this turn" }) };
    }
    const result = await checkRecallRelevance({
      ownerMessage: query,
      candidates,
      model: target.model,
      ...(deps.budgetMs !== undefined ? { budgetMs: deps.budgetMs } : {}),
      ...(deps.now ? { now: deps.now } : {}),
      decide: ({ state, timeoutMs }) => withUsagePurpose("recall_relevance", () => deps.gate.decide({ target, definition: RECALL_RELEVANCE_DEFINITION, state, timeoutMs })),
    });
    return { drop: result.drop, summary: { ...result.summary, model: target.name } };
  };
}

/** The per-turn event's one line: counts only. */
export function recallCheckEventText(summary: { outcome: string; candidates: number; dropped: number; keptUncertain: number; timedOut: number; errors: number }): string {
  const base = summary.outcome === "checked"
    ? `Recall check: ${summary.dropped} of ${summary.candidates} recalled memories left out as not relevant${summary.keptUncertain ? `, ${summary.keptUncertain} kept as uncertain` : ""}${summary.timedOut ? `, ${summary.timedOut} kept unanswered at the time budget` : ""}${summary.errors ? `, ${summary.errors} kept after an error` : ""}.`
    : summary.outcome === "not_ready"
      ? `Recall check: the decision model is not validated yet, so all ${summary.candidates} recalled memories were kept.`
      : summary.outcome === "refused"
        ? `Recall check: the decision model is refused, so all ${summary.candidates} recalled memories were kept (see doctor).`
        : `Recall check: failed, so all ${summary.candidates} recalled memories were kept.`;
  return `${base} The decision model is not calibrated.`;
}
