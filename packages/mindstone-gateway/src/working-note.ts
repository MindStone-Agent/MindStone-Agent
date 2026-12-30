/**
 * The working note's maintainer (#317 phase 2, PR 2; #201): a sibling of the learning queue
 * (memory-learning.ts) with the same rules.
 *
 * - Which messages: only owner messages the caller recorded as pending, and the caller records only a
 *   turn that passes PR 1's gate (memoryLearningEligible, learningSourceAllowed, not
 *   learningTurnHasOutsideText). An edited or regenerated message is read too (PR 1's learning skips it);
 *   the messages it took back leave the queue and are remembered as `retracted`. The maintainer never
 *   sees an assistant reply or a tool's output.
 * - When: off the reply path, after the turn that made an update due (workingNoteUpdateDue: 6 trusted
 *   owner messages wait unread, or an unread one left the context window this turn), in every context
 *   policy. One update at a time; a conversation already waiting is not queued twice; nothing is queued
 *   during a pause. Each update checks the live config first: a note or learning turned off since makes
 *   no call.
 * - The decision: typed questions (core's workingNoteDefinition) answered by the decision model over
 *   /v1/systemone, through the gateway's DecisionModelGate, turned into ops in code (workingNoteOpsFromRun):
 *   an uncertain answer is no change, and a rule needs its own answers certain (its rule and own-words answers). The writer
 *   (`routing.backgroundWriterModel`, else the turn's chat model; never the decision model, which can't
 *   write) writes one line per added item from the cited owner message only.
 * - Timeouts, backoff: PR 1's (60 s warm, 120 s cold, a pause from 30 s doubling to 30 min after a
 *   failure). No retry and no loop.
 * - Fail open for the turn: nothing here blocks or delays a reply, and a fault leaves the note in place
 *   as it was. Fail closed for rules: a fault adds no rule.
 * - The record: one `working_note_update` event in the transcript with the outcome, ops, item ids, models,
 *   the answers (values and probabilities), the Definition's name, version and hash, and "not calibrated";
 *   no prose.
 */
import type { ClassificationCallScope, MindStoneConfig, MindStoneRuntimePaths, TranscriptEntry } from "@mindstone-agent/core";
import { isClassificationRefusal, withClassificationScope } from "@mindstone-agent/core";
import {
  DECISION_NOT_CALIBRATED,
  WORKING_NOTE_SLICE_MAX,
  applyWorkingNoteUpdate,
  cleanWorkingNoteLine,
  decisionAnswersRecord,
  liveWorkingNoteItems,
  readWorkingNote,
  agentStoreKey,
  redactSecrets,
  DecisionError,
  decisionRequestGroups,
  workingNoteDecisionInput,
  workingNoteOpsFromRun,
  workingNoteSettings,
  workingNoteWriterPrompt,
  workingNoteWriterSystemPrompt,
  writeWorkingNote,
  type DecisionModelTarget,
  type WorkingNoteAddition,
  type WorkingNoteMessage,
  withUsagePurpose,
} from "@mindstone-agent/core";
import { DecisionModelRefusedError, type DecideResult, type DecisionCall } from "./decision-model.js";
import {
  LEARNING_BACKOFF_BASE_MS,
  LEARNING_BACKOFF_MAX_MS,
  LEARNING_COLD_TIMEOUT_MS,
  LEARNING_DECISION_TIMEOUT_MS,
  LEARNING_QUEUE_MAX,
  LEARNING_WARM_FOR_MS,
  LEARNING_WRITER_MAX_TOKENS,
  LEARNING_WRITER_TIMEOUT_MS,
  decisionErrorText,
  type BackgroundCall,
} from "./memory-learning.js";

export type WorkingNoteJob = {
  config: MindStoneConfig | undefined;
  /** The turn's agent store (#391): the note, the transcript it reads and the event it writes. Absent: the deps' paths. */
  paths?: MindStoneRuntimePaths;
  sessionKey: string;
  agentId: string;
  /** The turn that made the update due: the event is written under its run. */
  runId: string;
  source?: TranscriptEntry["source"];
  /** The model the turn actually ran on: the writer when no background writer is set. */
  chatModel?: string;
  /**
   * Data classification (#324 PR 3, §3.4 M11): `skip` when the conversation's level is above
   * memory.maxLevel or above what the decision model or the writer is cleared for (nothing is sent);
   * otherwise the scope the writer's call runs in. Absent with classification off.
   */
  classification?: { skip?: string; scope?: ClassificationCallScope };
};

export type WorkingNoteDeps = {
  /** The writer's call (a chat model). */
  call: BackgroundCall;
  /** The decision: a Definition run on the decision model (DecisionModelGate.decide). */
  decide: DecisionCall;
  appendEvent: (input: { sessionKey: string; agentId: string; runId: string; source?: TranscriptEntry["source"]; text: string; metadata: Record<string, unknown>; paths?: MindStoneRuntimePaths }) => void;
  /** The conversation's transcript, to read the pending owner messages' text, in the job's agent store. */
  readEntries: (sessionKey: string, paths?: MindStoneRuntimePaths) => TranscriptEntry[];
  paths?: () => MindStoneRuntimePaths | undefined;
  /** The config as it is when the update runs (the gateway's loader); absent: the job's. */
  liveConfig?: () => MindStoneConfig | undefined;
  /**
   * Runs a job in its agent store (#391 part b): drops it (undefined) when that store is a User agent that was removed,
   * and counts it as running there until it settles, so a removal waits for it. Absent: the job just runs.
   */
  inStore?: <T>(paths: MindStoneRuntimePaths | undefined, work: () => Promise<T>) => Promise<T | undefined>;
  now?: () => number;
};

/** How much the update's deadline grows for each request after its first (the decision is one request per group). */
export const WORKING_NOTE_DECISION_PER_REQUEST_MS = 5_000;

type Outcome = "updated" | "unchanged" | "invalid" | "refused" | "failed" | "writer_failed" | "write_failed" | "skipped_backoff" | "skipped_queue" | "skipped_classification" | "nothing_to_read";

export class WorkingNoteMaintainer {
  readonly #deps: WorkingNoteDeps;
  #tail: Promise<void> = Promise.resolve();
  #waiting = 0;
  readonly #queued = new Set<string>();
  #failures = 0;
  #pausedUntil = 0;
  /** The pause a skipped_backoff event was already recorded for: at most one per pause. */
  #skipRecordedFor = 0;
  readonly #lastAnswered = new Map<string, number>();
  /** The refusal last recorded: a refused model is recorded once, not on every update. */
  #refusalRecorded: string | undefined;

  constructor(deps: WorkingNoteDeps) {
    this.#deps = deps;
  }

  #now(): number {
    return this.#deps.now?.() ?? Date.now();
  }

  /** The job's agent store: its own paths, else the deps'. */
  #pathsOf(job: WorkingNoteJob): MindStoneRuntimePaths | undefined {
    return job.paths ?? this.#deps.paths?.();
  }

  /** One waiting update per conversation of one agent store (#391): the same session key in two stores is two conversations. */
  #queueKey(job: WorkingNoteJob): string {
    const paths = this.#pathsOf(job);
    return `${paths ? agentStoreKey(paths) : "default"}\u0000${job.sessionKey}`;
  }

  #timeout(model: string, warmMs: number): number {
    const last = this.#lastAnswered.get(model);
    return last !== undefined && this.#now() - last < LEARNING_WARM_FOR_MS ? warmMs : LEARNING_COLD_TIMEOUT_MS;
  }

  #failed(): number {
    this.#failures += 1;
    const pause = Math.min(LEARNING_BACKOFF_MAX_MS, LEARNING_BACKOFF_BASE_MS * 2 ** (this.#failures - 1));
    this.#pausedUntil = this.#now() + pause;
    return pause;
  }

  /** Resolves when every queued update is done (tests and shutdown). */
  idle(): Promise<void> {
    return this.#tail;
  }

  /** Never throws and never waits: the turn's reply goes out whatever happens here. */
  enqueue(job: WorkingNoteJob): void {
    const settings = workingNoteSettings(job.config, this.#pathsOf(job));
    if (!settings.on || !settings.decisionModel || !settings.decision) return;
    // Data classification: a conversation the decision model, the writer or memory isn't cleared for is never sent.
    if (job.classification?.skip) {
      this.#record(job, "skipped_classification", { model: settings.decisionModel, reason: job.classification.skip });
      return;
    }
    // In a pause nothing is queued, and the pause is recorded once, not on every turn.
    if (this.#now() < this.#pausedUntil) {
      this.#recordSkip(job, settings.decisionModel);
      return;
    }
    // One waiting update per conversation: it reads every pending message when it runs.
    const queueKey = this.#queueKey(job);
    if (this.#queued.has(queueKey)) return;
    if (this.#waiting >= LEARNING_QUEUE_MAX) {
      this.#record(job, "skipped_queue", { model: settings.decisionModel, error: `${LEARNING_QUEUE_MAX} updates already wait` });
      return;
    }
    this.#waiting += 1;
    this.#queued.add(queueKey);
    this.#tail = this.#tail
      .then(async () => {
        await new Promise<void>((resolve) => setImmediate(resolve));
        this.#queued.delete(queueKey);
        // Settings as they are now, not when the turn queued this: turned off since means no call.
        const config = this.#deps.liveConfig ? this.#deps.liveConfig() : job.config;
        const live = workingNoteSettings(config, this.#pathsOf(job));
        if (!live.on || !live.decisionModel || !live.decision) return;
        // The writer's call runs in the conversation's classification scope (not the turn's own, which has closed).
        const scope = job.classification?.scope;
        const run = () => (scope ? withClassificationScope(scope, () => this.#update({ ...job, config }, live.decision!, live.writerModel)) : this.#update({ ...job, config }, live.decision!, live.writerModel));
        await (this.#deps.inStore ? this.#deps.inStore(this.#pathsOf(job), run) : run()); // working note job
      })
      .catch((error: unknown) => {
        console.warn(`[mindstone] the working note update failed: ${error instanceof Error ? error.message : String(error)}`);
      })
      .finally(() => {
        this.#queued.delete(queueKey);
        this.#waiting -= 1;
      });
  }

  /** A slice that can't be sent (over the limits even cut short, or refused locally): it leaves the queue, recorded, no pause. */
  #dropUnsendable(job: WorkingNoteJob, model: string, ids: string[], why: string): void {
    try {
      const fresh = readWorkingNote(job.sessionKey, this.#pathsOf(job));
      writeWorkingNote({ ...fresh, pending: fresh.pending.filter((id) => !ids.includes(id)) }, this.#pathsOf(job));
    } catch {
      // The queue is tidied on the next update.
    }
    console.warn(`[mindstone] the working note's decision request could not be sent (${why}); those messages leave the queue (they stay recallable)`);
    this.#record(job, "invalid", { model, purpose: "working_note_decision", error: why, sliceEntryIds: ids });
  }

  #recordSkip(job: WorkingNoteJob, model: string): void {
    if (this.#skipRecordedFor === this.#pausedUntil) return;
    this.#skipRecordedFor = this.#pausedUntil;
    this.#record(job, "skipped_backoff", { model, pausedUntil: new Date(this.#pausedUntil).toISOString() });
  }

  #record(job: WorkingNoteJob, outcome: Outcome, detail: Record<string, unknown>): void {
    const ops = detail.ops as { added?: unknown[]; closed?: unknown[]; noWriterDropped?: number } | undefined;
    const base = outcome === "updated"
      ? `Working note updated: ${ops?.added?.length ?? 0} added, ${ops?.closed?.length ?? 0} closed.`
      : outcome === "refused"
        ? "Working note: the decision model is refused, so the note's background updates stay off until it is fixed (see doctor)."
        : outcome === "skipped_classification"
          ? `Working note: skipped by data classification (${String(detail.reason ?? "not cleared")}); nothing was sent.`
        : `Working note: ${outcome.replace(/_/g, " ")}.`;
    // Every decision that ran says plainly that its bands are not calibrated.
    const dropped = ops?.noWriterDropped ? ` ${ops.noWriterDropped} add(s) dropped: no chat model is known to write them.` : "";
    const text = `${base}${dropped} The decision model is not calibrated.`;
    try {
      const paths = this.#pathsOf(job);
      this.#deps.appendEvent({ sessionKey: job.sessionKey, agentId: job.agentId, runId: job.runId, source: job.source, text, metadata: { event: "working_note_update", outcome, calibration: DECISION_NOT_CALIBRATED, ...detail }, ...(paths ? { paths } : {}) });
    } catch (error) {
      console.warn(`[mindstone] the working note update could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  async #update(job: WorkingNoteJob, target: DecisionModelTarget, writerModel: string | undefined): Promise<void> {
    const decisionModel = target.name;
    if (this.#now() < this.#pausedUntil) {
      this.#recordSkip(job, decisionModel);
      return;
    }
    const paths = this.#pathsOf(job);
    const before = readWorkingNote(job.sessionKey, paths);
    const sliceIds = before.pending.slice(0, WORKING_NOTE_SLICE_MAX);
    // Only user messages of this conversation, by the ids the gate recorded.
    const byId = new Map(this.#deps.readEntries(job.sessionKey, paths).filter((entry) => entry.role === "user").map((entry) => [entry.id, entry]));
    const allMessages: WorkingNoteMessage[] = sliceIds.flatMap((id) => {
      const entry = byId.get(id);
      return entry && typeof entry.text === "string" && entry.text.trim() ? [{ id, text: entry.text }] : [];
    });
    if (allMessages.length === 0) {
      // Nothing readable (the messages are gone or empty): they leave the queue, the note stays.
      if (sliceIds.length) {
        const fresh = readWorkingNote(job.sessionKey, paths);
        writeWorkingNote({ ...fresh, pending: fresh.pending.filter((id) => !sliceIds.includes(id)) }, paths);
      }
      this.#record(job, "nothing_to_read", { sliceEntryIds: sliceIds });
      return;
    }
    // Only live items: an expired one is no longer in the prompt, and is dropped by this update.
    const liveItems = liveWorkingNoteItems(before.items, new Date(this.#now()));
    const itemsShown = liveItems.map((item) => ({ id: item.id, class: item.class, text: item.text }));
    // Within the request limits (UTF-8 bytes): a shorter cut per message, then fewer messages (the rest stay pending).
    const input = workingNoteDecisionInput({ messages: allMessages, items: itemsShown, model: target.model });
    if (!input) {
      this.#dropUnsendable(job, decisionModel, sliceIds, "the update's messages don't fit the decision request's limits even cut short");
      return;
    }
    const messages = input.messages;
    const started = this.#now();
    let run: DecideResult;
    try {
      run = await withUsagePurpose("working_note_decision", () => this.#deps.decide({
        target,
        definition: input.definition,
        state: input.state,
        // One deadline for the update's requests (up to 36: one per message, one per item, one per own-words
        // question): PR 1's cold or warm base for the first, plus a little for each further request.
        timeoutMs: this.#timeout(decisionModel, LEARNING_DECISION_TIMEOUT_MS) + WORKING_NOTE_DECISION_PER_REQUEST_MS * Math.max(0, decisionRequestGroups(input.definition).length - 1),
      }));
    } catch (error) {
      this.#lastAnswered.delete(decisionModel);
      // Data classification refused the call (nothing sent): a skip, never a failure that pauses updates.
      if (isClassificationRefusal(error)) {
        this.#record(job, "skipped_classification", { model: decisionModel, reason: error instanceof Error ? error.message : "refused", sliceEntryIds: sliceIds });
        return;
      }
      if (error instanceof DecisionError && (error.kind === "invalid_input" || error.kind === "too_large")) {
        // Refused locally, before anything was sent (invalid input, or over 65,536 bytes even after the budget):
        // asking again would fail the same way. This slice leaves the queue (it stays recallable), and nothing
        // pauses. A server's own 413 (server_too_large) is a failure like any other: recorded and paused.
        this.#dropUnsendable(job, decisionModel, messages.map((message) => message.id), decisionErrorText(error));
        return;
      }
      if (error instanceof DecisionModelRefusedError) {
        // Refused: no pause and no retry; the gate holds the refusal, and it is recorded once. The pending
        // messages stay; the note stays as it was.
        const key = `${decisionModel}|${error.message}`;
        if (this.#refusalRecorded !== key) {
          this.#refusalRecorded = key;
          console.warn(`[mindstone] the working note's decision model ${decisionModel} is refused (${redactSecrets(error.message).slice(0, 300)}); the note's background updates stay off until it is fixed`);
          this.#record(job, "refused", { model: decisionModel, purpose: "working_note_decision", error: redactSecrets(error.message).slice(0, 300), ...(error.fix ? { fix: error.fix } : {}), sliceEntryIds: sliceIds });
        }
        return;
      }
      const message = decisionErrorText(error);
      const pause = this.#failed();
      console.warn(`[mindstone] the working note's decision model ${decisionModel} failed (${message}); updates pause for ${Math.round(pause / 1000)} s`);
      // The pending messages stay for the next update; the note stays as it was.
      this.#record(job, "failed", { model: decisionModel, purpose: "working_note_decision", durationMs: this.#now() - started, error: message, pausedForMs: pause, sliceEntryIds: sliceIds });
      return;
    }
    this.#refusalRecorded = undefined;
    this.#lastAnswered.set(decisionModel, this.#now());
    const decisionCall: Record<string, unknown> = {
      model: run.model,
      purpose: "working_note_decision",
      durationMs: this.#now() - started,
      requests: run.requests,
      definition: run.definition,
      answers: decisionAnswersRecord(run),
      calibrated: false,
      calibration: DECISION_NOT_CALIBRATED,
    };
    const readIds = messages.map((message) => message.id);
    const parsed = workingNoteOpsFromRun(run, { messages, items: liveItems });
    if (parsed.repairs.length) {
      // Names and counts only, never text.
      console.warn(`[mindstone] the working note's decision was repaired (${parsed.repairs.join("; ")}); the rest stands`);
      decisionCall.repairs = parsed.repairs;
    }
    const writer = writerModel ?? job.chatModel;
    let noWriterDropped = 0;
    if (!writer && parsed.ops.add.length) {
      // No chat model known to write the lines: the adds are dropped (named in the repairs), the closes still
      // apply, and the read messages leave the queue, so a later turn doesn't ask about them again.
      noWriterDropped = parsed.ops.add.length;
      parsed.ops.add = [];
      decisionCall.repairs = [...((decisionCall.repairs as string[] | undefined) ?? []), `dropped ${noWriterDropped} add(s): no chat model is known to write them`];
      console.warn(`[mindstone] the working note dropped ${noWriterDropped} add(s): no chat model is known to write them`);
    }
    // The writer: one line per added item, from the cited owner messages only (set whenever there is an add).
    const writerId = writer ?? "";
    const additions: WorkingNoteAddition[] = [];
    const writers: Array<Record<string, unknown>> = [];
    let writerEmpty = 0;
    const textById = new Map(messages.map((message) => [message.id, message]));
    for (const add of parsed.ops.add) {
      const cited = add.source_entry_ids.map((id) => textById.get(id)).filter((message): message is WorkingNoteMessage => Boolean(message));
      const writerStarted = this.#now();
      let written: Awaited<ReturnType<BackgroundCall>>;
      try {
        written = await withUsagePurpose("working_note_writer", () => this.#deps.call({
          config: job.config,
          model: writerId,
          system: workingNoteWriterSystemPrompt(add.class),
          user: workingNoteWriterPrompt(cited),
          maxTokens: LEARNING_WRITER_MAX_TOKENS,
          timeoutMs: this.#timeout(writerId, LEARNING_WRITER_TIMEOUT_MS),
        }));
      } catch (error) {
        // Data classification refused the writer (nothing sent): a skip, not a failure that pauses updates.
        if (isClassificationRefusal(error)) {
          this.#record(job, "skipped_classification", { ...decisionCall, model: writerId, reason: error instanceof Error ? error.message : "refused", sliceEntryIds: sliceIds });
          return;
        }
        const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
        this.#lastAnswered.delete(writerId);
        const pause = this.#failed();
        console.warn(`[mindstone] the working note's writer ${writerId} failed (${message}); the note is unchanged, and updates pause for ${Math.round(pause / 1000)} s`);
        // Nothing of this update is applied: the note stays the last good one, the messages stay pending.
        this.#record(job, "writer_failed", { ...decisionCall, writer: { model: writerId, purpose: "working_note_writer", durationMs: this.#now() - writerStarted, error: message }, pausedForMs: pause, sliceEntryIds: sliceIds });
        return;
      }
      this.#lastAnswered.set(writerId, this.#now());
      writers.push({ model: written.model, purpose: "working_note_writer", durationMs: this.#now() - writerStarted, usage: written.usage });
      const line = cleanWorkingNoteLine(written.text);
      if (!line) {
        writerEmpty += 1;
        continue;
      }
      additions.push({ class: add.class, text: line, source_entry_ids: add.source_entry_ids, importance: add.importance, models: { decision: run.model, writer: written.model } });
    }
    this.#failures = 0;
    let report: ReturnType<typeof applyWorkingNoteUpdate>["report"];
    let itemIds: string[];
    try {
      // Read again: a turn may have recorded another pending message while the models answered, or an edit may
      // have taken back a message this update read. A source taken back since (in `retracted`, or no longer
      // waiting) is dropped, and an addition left with no source is dropped (a repair). Each addition cites the one
      // message it was asked about, so a rule is either untouched (it stands) or left with no source (dropped).
      const fresh = readWorkingNote(job.sessionKey, paths);
      const gone = new Set([...(fresh.retracted ?? []), ...readIds.filter((id) => !fresh.pending.includes(id))]);
      let goneSources = 0;
      let goneAdds = 0;
      const kept: WorkingNoteAddition[] = [];
      for (const addition of additions) {
        const sources = addition.source_entry_ids.filter((id) => !gone.has(id));
        goneSources += addition.source_entry_ids.length - sources.length;
        if (sources.length === 0) {
          goneAdds += 1;
          continue;
        }
        kept.push({ ...addition, source_entry_ids: sources });
      }
      if (goneSources) {
        const repairs = [...((decisionCall.repairs as string[] | undefined) ?? []), `dropped ${goneSources} source id(s) taken back while the models answered${goneAdds ? `, and ${goneAdds} add(s) left with none` : ""}`];
        decisionCall.repairs = repairs;
        console.warn(`[mindstone] the working note's update dropped ${goneSources} source id(s) taken back while the models answered`);
      }
      const applied = applyWorkingNoteUpdate(fresh, { additions: kept, close: parsed.ops.close, readEntryIds: readIds, now: new Date(this.#now()) });
      writeWorkingNote(applied.state, paths);
      report = applied.report;
      itemIds = applied.state.items.map((item) => item.id);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      console.warn(`[mindstone] the working note could not be written: ${message}`);
      this.#record(job, "write_failed", { ...decisionCall, writers, error: message.slice(0, 300), sliceEntryIds: sliceIds });
      return;
    }
    if (report.droppedUnread) console.warn(`[mindstone] the working note's queue dropped ${report.droppedUnread} unread owner message(s) past its ceiling since the last update (they stay recallable)`);
    const changed = report.added.length + report.closed.length + report.expired.length + report.aged.length > 0;
    this.#record(job, changed ? "updated" : "unchanged", {
      ...decisionCall,
      writers,
      ops: { ...report, writerEmpty, rulesRefused: parsed.rulesRefused, uncertain: parsed.uncertain, noWriterDropped },
      itemIds,
      sliceEntryIds: readIds,
      models: { decision: run.model, writer: writers.length ? writers[0]!.model : undefined },
    });
  }
}
