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
 * - The decision: one structured call to `routing.backgroundDecisionModel` (core's
 *   WORKING_NOTE_OPS_SCHEMA), parsed by parseWorkingNoteOps. The writer (`routing.backgroundWriterModel`,
 *   else the turn's chat model, else the decision model) writes one line per added item from the cited
 *   owner messages only.
 * - Timeouts, backoff: PR 1's (60 s warm, 120 s cold, a pause from 30 s doubling to 30 min after a
 *   failure). No retry and no loop.
 * - Fail open for the turn: nothing here blocks or delays a reply, and a fault leaves the note in place
 *   as it was. Fail closed for rules: a fault adds no rule.
 * - The record: one `working_note_update` event in the transcript with the outcome, ops, item ids and
 *   models, and no prose.
 */
import type { MindStoneConfig, MindStoneRuntimePaths, TranscriptEntry } from "@mindstone-agent/core";
import {
  WORKING_NOTE_DECISION_SYSTEM_PROMPT,
  WORKING_NOTE_OPS_SCHEMA,
  WORKING_NOTE_SLICE_MAX,
  applyWorkingNoteUpdate,
  cleanWorkingNoteLine,
  liveWorkingNoteItems,
  parseWorkingNoteOps,
  readWorkingNote,
  redactSecrets,
  workingNoteDecisionPrompt,
  workingNoteSettings,
  workingNoteWriterPrompt,
  workingNoteWriterSystemPrompt,
  writeWorkingNote,
  type WorkingNoteAddition,
  type WorkingNoteMessage,
  withUsagePurpose,
} from "@mindstone-agent/core";
import {
  LEARNING_BACKOFF_BASE_MS,
  LEARNING_BACKOFF_MAX_MS,
  LEARNING_COLD_TIMEOUT_MS,
  LEARNING_DECISION_MAX_TOKENS,
  LEARNING_DECISION_TIMEOUT_MS,
  LEARNING_QUEUE_MAX,
  LEARNING_WARM_FOR_MS,
  LEARNING_WRITER_MAX_TOKENS,
  LEARNING_WRITER_TIMEOUT_MS,
  type BackgroundCall,
} from "./memory-learning.js";

export type WorkingNoteJob = {
  config: MindStoneConfig | undefined;
  sessionKey: string;
  agentId: string;
  /** The turn that made the update due: the event is written under its run. */
  runId: string;
  source?: TranscriptEntry["source"];
  /** The model the turn actually ran on: the writer when no background writer is set. */
  chatModel?: string;
};

export type WorkingNoteDeps = {
  call: BackgroundCall;
  appendEvent: (input: { sessionKey: string; agentId: string; runId: string; source?: TranscriptEntry["source"]; text: string; metadata: Record<string, unknown> }) => void;
  /** The conversation's transcript, to read the pending owner messages' text. */
  readEntries: (sessionKey: string) => TranscriptEntry[];
  paths?: () => MindStoneRuntimePaths | undefined;
  /** The config as it is when the update runs (the gateway's loader); absent: the job's. */
  liveConfig?: () => MindStoneConfig | undefined;
  now?: () => number;
};

type Outcome = "updated" | "unchanged" | "invalid" | "failed" | "writer_failed" | "write_failed" | "skipped_backoff" | "skipped_queue" | "nothing_to_read";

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

  constructor(deps: WorkingNoteDeps) {
    this.#deps = deps;
  }

  #now(): number {
    return this.#deps.now?.() ?? Date.now();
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
    const settings = workingNoteSettings(job.config);
    if (!settings.on || !settings.decisionModel) return;
    // In a pause nothing is queued, and the pause is recorded once, not on every turn.
    if (this.#now() < this.#pausedUntil) {
      this.#recordSkip(job, settings.decisionModel);
      return;
    }
    // One waiting update per conversation: it reads every pending message when it runs.
    if (this.#queued.has(job.sessionKey)) return;
    if (this.#waiting >= LEARNING_QUEUE_MAX) {
      this.#record(job, "skipped_queue", { model: settings.decisionModel, error: `${LEARNING_QUEUE_MAX} updates already wait` });
      return;
    }
    this.#waiting += 1;
    this.#queued.add(job.sessionKey);
    this.#tail = this.#tail
      .then(async () => {
        await new Promise<void>((resolve) => setImmediate(resolve));
        this.#queued.delete(job.sessionKey);
        // Settings as they are now, not when the turn queued this: turned off since means no call.
        const config = this.#deps.liveConfig ? this.#deps.liveConfig() : job.config;
        const live = workingNoteSettings(config);
        if (!live.on || !live.decisionModel) return;
        await this.#update({ ...job, config }, live.decisionModel, live.writerModel);
      })
      .catch((error: unknown) => {
        console.warn(`[mindstone] the working note update failed: ${error instanceof Error ? error.message : String(error)}`);
      })
      .finally(() => {
        this.#queued.delete(job.sessionKey);
        this.#waiting -= 1;
      });
  }

  #recordSkip(job: WorkingNoteJob, model: string): void {
    if (this.#skipRecordedFor === this.#pausedUntil) return;
    this.#skipRecordedFor = this.#pausedUntil;
    this.#record(job, "skipped_backoff", { model, pausedUntil: new Date(this.#pausedUntil).toISOString() });
  }

  #record(job: WorkingNoteJob, outcome: Outcome, detail: Record<string, unknown>): void {
    const ops = detail.ops as { added?: unknown[]; closed?: unknown[] } | undefined;
    const text = outcome === "updated"
      ? `Working note updated: ${ops?.added?.length ?? 0} added, ${ops?.closed?.length ?? 0} closed.`
      : `Working note: ${outcome.replace(/_/g, " ")}.`;
    try {
      this.#deps.appendEvent({ sessionKey: job.sessionKey, agentId: job.agentId, runId: job.runId, source: job.source, text, metadata: { event: "working_note_update", outcome, ...detail } });
    } catch (error) {
      console.warn(`[mindstone] the working note update could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  async #update(job: WorkingNoteJob, decisionModel: string, writerModel: string | undefined): Promise<void> {
    if (this.#now() < this.#pausedUntil) {
      this.#recordSkip(job, decisionModel);
      return;
    }
    const paths = this.#deps.paths?.();
    const before = readWorkingNote(job.sessionKey, paths);
    const sliceIds = before.pending.slice(0, WORKING_NOTE_SLICE_MAX);
    // Only user messages of this conversation, by the ids the gate recorded.
    const byId = new Map(this.#deps.readEntries(job.sessionKey).filter((entry) => entry.role === "user").map((entry) => [entry.id, entry]));
    const messages: WorkingNoteMessage[] = sliceIds.flatMap((id) => {
      const entry = byId.get(id);
      return entry && typeof entry.text === "string" && entry.text.trim() ? [{ id, text: entry.text }] : [];
    });
    if (messages.length === 0) {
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
    const started = this.#now();
    let answer: Awaited<ReturnType<BackgroundCall>>;
    try {
      answer = await withUsagePurpose("working_note_decision", () => this.#deps.call({
        config: job.config,
        model: decisionModel,
        system: WORKING_NOTE_DECISION_SYSTEM_PROMPT,
        user: workingNoteDecisionPrompt({ messages, items: itemsShown }),
        maxTokens: LEARNING_DECISION_MAX_TOKENS,
        timeoutMs: this.#timeout(decisionModel, LEARNING_DECISION_TIMEOUT_MS),
        jsonSchema: { name: "working_note_ops", schema: WORKING_NOTE_OPS_SCHEMA as unknown as Record<string, unknown> },
      }));
    } catch (error) {
      const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
      this.#lastAnswered.delete(decisionModel);
      const pause = this.#failed();
      console.warn(`[mindstone] the working note's decision model ${decisionModel} failed (${message}); updates pause for ${Math.round(pause / 1000)} s`);
      // The pending messages stay for the next update; the note stays as it was.
      this.#record(job, "failed", { model: decisionModel, purpose: "working_note_decision", durationMs: this.#now() - started, error: message, pausedForMs: pause, sliceEntryIds: sliceIds });
      return;
    }
    this.#lastAnswered.set(decisionModel, this.#now());
    const decisionCall: Record<string, unknown> = { model: answer.model, purpose: "working_note_decision", durationMs: this.#now() - started, usage: answer.usage, structured: answer.structured };
    const readIds = messages.map((message) => message.id);
    const parsed = parseWorkingNoteOps(answer.text, { ownerMessageIds: readIds, itemIds: liveItems.map((item) => item.id) });
    if (!parsed.ok) {
      this.#failures = 0;
      console.warn(`[mindstone] the working note's decision was invalid (${parsed.error}); the note is unchanged`);
      // Read, and nothing came of it: the messages leave the queue (they stay recallable).
      try {
        const fresh = readWorkingNote(job.sessionKey, paths);
        writeWorkingNote({ ...fresh, pending: fresh.pending.filter((id) => !sliceIds.includes(id)) }, paths);
      } catch {
        // The queue is tidied on the next update.
      }
      this.#record(job, "invalid", { ...decisionCall, error: parsed.error, sliceEntryIds: sliceIds });
      return;
    }
    if (parsed.repairs.length) {
      // Names and counts only, never the answer's text.
      console.warn(`[mindstone] the working note's decision was repaired (${parsed.repairs.join("; ")}); the rest stands`);
      decisionCall.repairs = parsed.repairs;
    }
    // The writer: one line per added item, from the cited owner messages only.
    const writer = writerModel ?? job.chatModel ?? decisionModel;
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
          model: writer,
          system: workingNoteWriterSystemPrompt(add.class),
          user: workingNoteWriterPrompt(cited),
          maxTokens: LEARNING_WRITER_MAX_TOKENS,
          timeoutMs: this.#timeout(writer, LEARNING_WRITER_TIMEOUT_MS),
        }));
      } catch (error) {
        const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
        this.#lastAnswered.delete(writer);
        const pause = this.#failed();
        console.warn(`[mindstone] the working note's writer ${writer} failed (${message}); the note is unchanged, and updates pause for ${Math.round(pause / 1000)} s`);
        // Nothing of this update is applied: the note stays the last good one, the messages stay pending.
        this.#record(job, "writer_failed", { ...decisionCall, writer: { model: writer, purpose: "working_note_writer", durationMs: this.#now() - writerStarted, error: message }, pausedForMs: pause, sliceEntryIds: sliceIds });
        return;
      }
      this.#lastAnswered.set(writer, this.#now());
      writers.push({ model: written.model, purpose: "working_note_writer", durationMs: this.#now() - writerStarted, usage: written.usage });
      const line = cleanWorkingNoteLine(written.text);
      if (!line) {
        writerEmpty += 1;
        continue;
      }
      additions.push({ class: add.class, text: line, source_entry_ids: add.source_entry_ids, importance: add.importance, models: { decision: answer.model, writer: written.model } });
    }
    this.#failures = 0;
    let report: ReturnType<typeof applyWorkingNoteUpdate>["report"];
    let rulesRefusedLate = 0;
    let itemIds: string[];
    try {
      // Read again: a turn may have recorded another pending message while the models answered, or an edit may
      // have taken back a message this update read. A source taken back since (in `retracted`, or no longer
      // waiting) is dropped, an addition left with no source is dropped, and either is a repair: no rule from
      // this answer.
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
        rulesRefusedLate = kept.filter((addition) => addition.class === "rule").length;
        if (rulesRefusedLate) repairs.push(`refused ${rulesRefusedLate} rule(s): a rule is added only from an answer that needed no repair`);
        decisionCall.repairs = repairs;
        console.warn(`[mindstone] the working note's update dropped ${goneSources} source id(s) taken back while the models answered`);
      }
      const applyAdditions = goneSources ? kept.filter((addition) => addition.class !== "rule") : kept;
      const applied = applyWorkingNoteUpdate(fresh, { additions: applyAdditions, close: parsed.ops.close, readEntryIds: readIds, now: new Date(this.#now()) });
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
      ops: { ...report, writerEmpty, rulesRefused: parsed.rulesRefused + rulesRefusedLate },
      itemIds,
      sliceEntryIds: readIds,
      models: { decision: answer.model, writer: writers.length ? writers[0]!.model : undefined },
    });
  }
}
