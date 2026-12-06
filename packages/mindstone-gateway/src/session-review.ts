/**
 * The session-end review (#317 phase 2, PR 3): a sibling of the learning queue (memory-learning.ts) and the
 * working note's maintainer (working-note.ts), with the same rules.
 *
 * - Which conversations: only turns the caller recorded in the conversation's marker, and the caller records
 *   only a turn that passes PR 1's gate (memoryLearningEligible, learningSourceAllowed, not
 *   learningTurnHasOutsideText, not a rewind). A Console user's, a connector's, a tenant's or any scoped
 *   run's turn is never recorded, so its conversation is never reviewed.
 * - When: a sweep (every SESSION_REVIEW_SWEEP_MS, started with the gateway and stopped on close, unref'd)
 *   finds conversations idle SESSION_REVIEW_IDLE_MS after their last recorded turn with at least
 *   SESSION_REVIEW_MIN_OWNER_MESSAGES unreviewed turns, and queues them. There is no "end of conversation"
 *   signal from the Console, so idle is the trigger. One review at a time, off any reply path; a
 *   conversation already waiting is not queued twice; nothing is queued during a pause. The live config is
 *   read before every background call: learning or the review turned off since means no call.
 * - The decision: one structured call to `routing.backgroundDecisionModel` (core's SESSION_REVIEW_SCHEMA),
 *   ids and enums only, parsed by parseSessionReviewDecision. It sees the owner messages and the replies
 *   (masked, bounded), never a tool's output.
 * - Lessons: each from its cited owner messages only (never a reply), written by the writer
 *   (`routing.backgroundWriterModel`, else the conversation's chat model, else the decision model) in the first
 *   person, saved with PR 1's writeLearnedMemory (kind `lesson`, source `session_review`) and indexed at once.
 *   An exact copy of a memory already learned from this conversation is skipped.
 * - Skill ideas: the writer drafts a skill from the cited owner messages; the draft goes through the same
 *   validator as a skill the agent proposes (parseSkillProposal) and onto the Approvals page as a
 *   `skill_install` card (connector `session-review`). Never installed here; approving needs what it needs
 *   today. At most SESSION_REVIEW_MAX_SKILL_IDEAS per review, and none while MAX_PENDING_COMPONENTS
 *   session-review cards wait.
 * - Timeouts, backoff: PR 1's (60 s warm, 120 s cold, a pause from 30 s doubling to 30 min after a failure).
 *   A failed decision keeps the turns for a later sweep, at most SESSION_REVIEW_MAX_ATTEMPTS times; a failed
 *   writer ends the review (what was written stays). No loop.
 * - The record: one `session_review` transcript event per review, with outcome, counts, ids, models,
 *   durations and usage, and no prose.
 */
import type { MindStoneConfig, MindStoneRuntimePaths, TranscriptEntry } from "@mindstone-agent/core";
import {
  ApprovalStore,
  MAX_PENDING_COMPONENTS,
  SESSION_REVIEW_IDLE_MS,
  SESSION_REVIEW_MAX_LEARNED_IDS,
  SESSION_REVIEW_SCHEMA,
  SESSION_REVIEW_SYSTEM_PROMPT,
  SESSION_REVIEW_LESSON_WRITER_SYSTEM_PROMPT,
  beginSessionReview,
  buildSessionReviewSlice,
  noteSessionReviewDone,
  clearSessionReviewMarkers,
  sessionReviewExplicitlyOff,
  summaryText,
  cleanLearnedMemoryText,
  dueSessionReviews,
  failSessionReviewAttempt,
  finishSessionReview,
  learnedMemoriesOfConversation,
  memoryConversationLabel,
  parseSessionReviewDecision,
  parseSkillProposal,
  readSessionReviewMarker,
  redactSecrets,
  sessionReviewDecisionPrompt,
  sessionReviewDue,
  sessionReviewLessonWriterPrompt,
  sessionReviewSettings,
  sessionReviewSkillDraft,
  sessionReviewSkillSummary,
  sessionReviewSkillWriterPrompt,
  sessionReviewSkillWriterSystemPrompt,
  writeLearnedMemory,
  type SessionReviewMarker,
  type SessionReviewOwnerMessage,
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

/** The connector id on a skill idea's approval card: where it came from. */
export const SESSION_REVIEW_ORIGIN = "session-review";
/** A drafted skill can be long: room for its instructions. */
export const SESSION_REVIEW_SKILL_WRITER_MAX_TOKENS = 4096;

export type SessionReviewDeps = {
  call: BackgroundCall;
  appendEvent: (input: { sessionKey: string; agentId: string; runId: string; source?: TranscriptEntry["source"]; text: string; metadata: Record<string, unknown> }) => void;
  /** The conversation's transcript. */
  readEntries: (sessionKey: string) => TranscriptEntry[];
  /** Indexes memory files just written (the one indexing entry point). */
  indexWritten: (config: MindStoneConfig | undefined) => void;
  /** The config as it is now (the gateway's loader). */
  liveConfig: () => MindStoneConfig | undefined;
  /**
   * The config as it is now, and whether it loaded without error (it exists and parses). Only a readable
   * config that is explicitly off forgets pending reviews. Absent: liveConfig, taken as readable.
   */
  liveConfigState?: () => { config: MindStoneConfig | undefined; readable: boolean };
  /** Records a lesson or card a review wrote (core's noteSessionReviewDone); a test can make it fail. */
  noteDone?: typeof noteSessionReviewDone;
  paths?: () => MindStoneRuntimePaths | undefined;
  /** The approvals store skill ideas go to. */
  approvals?: () => ApprovalStore;
  /** Whether a skill with this id is installed or built in (a skill idea never proposes a replacement). */
  skillExists?: (config: MindStoneConfig | undefined, id: string) => boolean;
  now?: () => number;
  /** How long a conversation must be idle; SESSION_REVIEW_IDLE_MS unless a test sets it. */
  idleMs?: number;
  /** The most markers one sweep reads; SESSION_REVIEW_SWEEP_MAX_FILES unless a test sets it. */
  maxSweepFiles?: number;
};

type Outcome = "reviewed" | "invalid" | "failed" | "writer_failed" | "nothing_to_read" | "forgotten";

type Usage = { model: string; purpose: string; durationMs: number; usage?: unknown; structured?: boolean; error?: string };

export class SessionReviewQueue {
  readonly #deps: SessionReviewDeps;
  #tail: Promise<void> = Promise.resolve();
  #waiting = 0;
  readonly #queued = new Set<string>();
  #failures = 0;
  #pausedUntil = 0;
  readonly #lastAnswered = new Map<string, number>();
  #timer: ReturnType<typeof setInterval> | undefined;
  /** Where the next sweep starts reading markers (the last one a capped sweep read). */
  #cursor: string | undefined;

  constructor(deps: SessionReviewDeps) {
    this.#deps = deps;
  }

  #now(): number {
    return this.#deps.now?.() ?? Date.now();
  }

  #idleMs(): number {
    return this.#deps.idleMs ?? SESSION_REVIEW_IDLE_MS;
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

  /** Resolves when every queued review is done (tests and shutdown). */
  idle(): Promise<void> {
    return this.#tail;
  }

  /** Whether the sweep timer is running. */
  get sweeping(): boolean {
    return this.#timer !== undefined;
  }

  /** Starts the sweep timer (unref'd: it never keeps the process alive). A second start is a no-op. */
  startSweep(intervalMs: number): void {
    if (this.#timer) return;
    this.#timer = setInterval(() => {
      try {
        this.sweep();
      } catch (error) {
        console.warn(`[mindstone] the session review sweep failed: ${error instanceof Error ? error.message : String(error)}`);
      }
    }, intervalMs);
    this.#timer.unref();
  }

  stopSweep(): void {
    if (this.#timer) clearInterval(this.#timer);
    this.#timer = undefined;
  }

  /**
   * The live config, and whether the review may run. A config that loaded without error and turns the
   * review or learning off explicitly forgets every pending review (every marker is deleted). An unreadable
   * config, a missing decision model or memory files being off change nothing: the markers stay.
   */
  #live(): { config: MindStoneConfig | undefined; on: boolean; decisionModel?: string; writerModel?: string } {
    const state = this.#deps.liveConfigState ? this.#deps.liveConfigState() : { config: this.#deps.liveConfig(), readable: true };
    const paths = this.#deps.paths?.();
    if (!state.readable) return { config: state.config, on: false };
    if (sessionReviewExplicitlyOff(state.config)) {
      try {
        const forgotten = clearSessionReviewMarkers(paths ?? undefined);
        if (forgotten) console.warn(`[mindstone] the session review or learning is off: ${forgotten} pending session review(s) forgotten`);
      } catch (error) {
        console.warn(`[mindstone] the pending session reviews could not be forgotten: ${error instanceof Error ? error.message : String(error)}`);
      }
      return { config: state.config, on: false };
    }
    const settings = sessionReviewSettings(state.config, paths);
    return { config: state.config, on: settings.on && Boolean(settings.decisionModel), decisionModel: settings.decisionModel, writerModel: settings.writerModel };
  }

  /**
   * Queues every conversation due now. Never throws for one bad marker; returns how many were queued.
   * Keeps a cursor so a sweep capped at the file limit carries on where the last one stopped.
   */
  sweep(): number {
    const paths = this.#deps.paths?.();
    if (!this.#live().on) return 0;
    if (this.#now() < this.#pausedUntil) return 0;
    const found = dueSessionReviews(paths ?? undefined, this.#now(), this.#idleMs(), { cursor: this.#cursor, ...(this.#deps.maxSweepFiles ? { maxFiles: this.#deps.maxSweepFiles } : {}) });
    this.#cursor = found.next;
    let queued = 0;
    for (const sessionKey of found.keys) {
      if (this.enqueue(sessionKey)) queued += 1;
    }
    return queued;
  }

  /** Never throws and never waits. False when not queued (paused, already waiting, the queue full). */
  enqueue(sessionKey: string): boolean {
    if (this.#now() < this.#pausedUntil) return false;
    if (this.#queued.has(sessionKey)) return false;
    if (this.#waiting >= LEARNING_QUEUE_MAX) return false;
    this.#waiting += 1;
    this.#queued.add(sessionKey);
    this.#tail = this.#tail
      .then(async () => {
        await new Promise<void>((resolve) => setImmediate(resolve));
        const live = this.#live();
        if (!live.on || !live.decisionModel) return;
        await this.#review(sessionKey, live.config, live.decisionModel);
      })
      .catch((error: unknown) => {
        console.warn(`[mindstone] the session review failed: ${error instanceof Error ? error.message : String(error)}`);
      })
      .finally(() => {
        this.#queued.delete(sessionKey);
        this.#waiting -= 1;
      });
    return true;
  }

  #record(marker: SessionReviewMarker, outcome: Outcome, detail: Record<string, unknown>): void {
    const lessons = (detail.lessons as unknown[] | undefined)?.length ?? 0;
    const cards = (detail.skillIdeas as unknown[] | undefined)?.length ?? 0;
    const text = outcome === "reviewed"
      ? `Session review: ${lessons} lesson(s) written, ${cards} skill idea(s) put on the Approvals page.`
      : `Session review: ${outcome.replace(/_/g, " ")}.`;
    try {
      this.#deps.appendEvent({ sessionKey: marker.sessionKey, agentId: marker.agentId, runId: marker.runId, source: marker.source, text, metadata: { event: "session_review", outcome, ...detail } });
    } catch (error) {
      console.warn(`[mindstone] the session review could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  /** The live settings before a background call: off since means no call (and an explicit off forgets the review). */
  #stillOn(): { config: MindStoneConfig | undefined; on: boolean; writerModel?: string } {
    const live = this.#live();
    return { config: live.config, on: live.on, writerModel: live.writerModel };
  }

  /** The review was forgotten mid-way (turned off): recorded, nothing more written, no marker touched. */
  #stopForgotten(marker: SessionReviewMarker, reviewId: string, lessonCounts: Record<string, number>, skillCounts: Record<string, number>): void {
    console.warn("[mindstone] the session review was forgotten while it ran (the review or learning was turned off); it stops here");
    this.#record(marker, "forgotten", { reviewId, lessonCounts, skillCounts });
  }

  async #review(sessionKey: string, config: MindStoneConfig | undefined, decisionModel: string): Promise<void> {
    const paths = this.#deps.paths?.();
    const marker = readSessionReviewMarker(sessionKey, paths);
    // Due when it was queued, and still (a turn since makes it wait for idle again).
    if (!marker || !sessionReviewDue(marker, this.#now(), this.#idleMs())) return;
    // A review in progress (it died with its gateway, or its decision failed) resumes with its own turns;
    // otherwise this review reads every unreviewed turn (the slice may leave the newest for later).
    const resumed = Boolean(marker.inProgress);
    const candidates = marker.inProgress ? marker.turns.filter((turn) => marker!.inProgress!.turnIds.includes(turn.userId)) : marker.turns;
    const slice = buildSessionReviewSlice(candidates, this.#deps.readEntries(sessionKey));
    const owner = slice.messages.filter((message) => message.role === "owner");
    // The turns this review takes out of the marker when it finishes: those it read, and those with nothing to read.
    const readIds = [...slice.turnsRead, ...slice.missing].map((turn) => turn.userId);
    const sliceCounts = { turns: marker.turns.length, read: slice.turnsRead.length, missing: slice.missing.length, leftForLater: slice.leftForLater, over_bound: slice.overBound, droppedUnreviewed: marker.droppedUnreviewed ?? 0, resumed };
    if (owner.length === 0) {
      // The messages are gone or empty: nothing to review; those turns leave the marker.
      finishSessionReview(sessionKey, readIds, paths, new Date(this.#now()), slice.later.map((turn) => turn.userId));
      this.#record(marker, "nothing_to_read", { slice: sliceCounts });
      return;
    }
    const progress = beginSessionReview(sessionKey, slice.turnsRead.map((turn) => turn.userId), paths, new Date(this.#now()));
    if (!progress) return;
    const reviewId = progress.reviewId;
    // Anything that throws from here on fails this attempt, and counts toward the cap of 3.
    try {
      await this.#reviewBegun({ sessionKey, config, decisionModel, paths, marker, slice, owner, readIds, sliceCounts, progress });
    } catch (error) {
      const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
      let attempt = { gaveUp: false, attempts: 0 };
      try {
        attempt = failSessionReviewAttempt(sessionKey, reviewId, paths, new Date(this.#now()));
      } catch {
        // The marker can't be written either: the review stays in progress as it was, and resumes.
      }
      console.warn(`[mindstone] the session review failed after it began (${message})${attempt.gaveUp ? `; this review's turns are dropped after ${attempt.attempts} failures` : ""}`);
      this.#record(marker, "failed", { reviewId, error: message, attempts: attempt.attempts, gaveUp: attempt.gaveUp, slice: sliceCounts });
    }
  }

  async #reviewBegun(ctx: {
    sessionKey: string;
    config: MindStoneConfig | undefined;
    decisionModel: string;
    paths: MindStoneRuntimePaths | undefined;
    marker: SessionReviewMarker;
    slice: ReturnType<typeof buildSessionReviewSlice>;
    owner: ReturnType<typeof buildSessionReviewSlice>["messages"];
    readIds: string[];
    sliceCounts: Record<string, unknown>;
    progress: NonNullable<ReturnType<typeof beginSessionReview>>;
  }): Promise<void> {
    const { sessionKey, config, decisionModel, paths, marker, slice, owner, readIds, sliceCounts, progress } = ctx;
    const reviewId = progress.reviewId;
    const noteDone = this.#deps.noteDone ?? noteSessionReviewDone;
    const carryOverIds = slice.later.map((turn) => turn.userId);
    // In memory and undone: an undone memory's sources count as already learned, so an undo sticks.
    const learned = learnedMemoriesOfConversation({ config, paths, sessionKey, includeUndone: true });
    const learnedIds = learned.filter((item) => !item.undone).slice(0, SESSION_REVIEW_MAX_LEARNED_IDS).map((item) => item.id);
    const memoryIds = [...new Set([...learnedIds, ...slice.messages.flatMap((message) => message.recalled ?? [])])];
    const sliceEntryIds = slice.messages.map((message) => message.id);
    const started = this.#now();
    let answer: Awaited<ReturnType<BackgroundCall>>;
    try {
      answer = await this.#deps.call({
        config,
        model: decisionModel,
        system: SESSION_REVIEW_SYSTEM_PROMPT,
        user: sessionReviewDecisionPrompt({ messages: slice.messages, learnedIds }),
        maxTokens: LEARNING_DECISION_MAX_TOKENS,
        timeoutMs: this.#timeout(decisionModel, LEARNING_DECISION_TIMEOUT_MS),
        jsonSchema: { name: "session_review", schema: SESSION_REVIEW_SCHEMA as unknown as Record<string, unknown> },
      });
    } catch (error) {
      const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
      this.#lastAnswered.delete(decisionModel);
      const pause = this.#failed();
      const attempt = failSessionReviewAttempt(sessionKey, reviewId, paths, new Date(this.#now()));
      console.warn(`[mindstone] the session review's decision model ${decisionModel} failed (${message}); reviews pause for ${Math.round(pause / 1000)} s${attempt.gaveUp ? `, and this review's ${progress.turnIds.length} turn(s) are dropped after ${attempt.attempts} failures` : ""}`);
      this.#record(marker, "failed", { reviewId, model: decisionModel, purpose: "session_review", durationMs: this.#now() - started, error: message, pausedForMs: pause, attempts: attempt.attempts, gaveUp: attempt.gaveUp, slice: sliceCounts });
      return;
    }
    this.#lastAnswered.set(decisionModel, this.#now());
    const decisionCall: Usage & { repairs?: string[] } = { model: answer.model, purpose: "session_review", durationMs: this.#now() - started, usage: answer.usage, structured: answer.structured };
    const parsed = parseSessionReviewDecision(answer.text, { ownerMessageIds: owner.map((message) => message.id), replyIds: slice.messages.filter((message) => message.role === "assistant").map((message) => message.id), memoryIds });
    if (!parsed.ok) {
      this.#failures = 0;
      console.warn(`[mindstone] the session review's decision was invalid (${parsed.error}); nothing was kept from it`);
      // Read, and nothing came of it: the turns leave the marker (they stay in the transcript, recallable).
      finishSessionReview(sessionKey, readIds, paths, new Date(this.#now()), carryOverIds);
      this.#record(marker, "invalid", { reviewId, ...decisionCall, error: parsed.error, slice: sliceCounts, sliceEntryIds });
      return;
    }
    if (parsed.repairs.length) {
      // Names and counts only, never the answer's text.
      console.warn(`[mindstone] the session review's decision was repaired (${parsed.repairs.join("; ")}); the rest stands`);
      decisionCall.repairs = parsed.repairs;
    }
    const decision = parsed.decision;
    const textById = new Map(owner.map((message) => [message.id, message.text]));
    const cited = (ids: readonly string[]): SessionReviewOwnerMessage[] => ids.flatMap((id) => (textById.has(id) ? [{ id, text: textById.get(id)! }] : []));
    // The reply each cited owner message got: the lesson's turn ids, as PR 1 records a turn's two.
    const replyOf = new Map(slice.turnsRead.map((turn) => [turn.userId, turn.replyId]));
    const writers: Usage[] = [];
    const lessonCounts = { proposed: decision.lessons.length, written: 0, writerEmpty: 0, already_learned: 0, deduped: 0, resumedDone: 0, retracted: 0, writeFailed: 0, refused: parsed.refused.lessons, turnedOff: 0 };
    const skillCounts = { proposed: decision.skill_ideas.length, carded: 0, writerEmpty: 0, invalid: 0, clash: 0, capped: 0, resumedDone: 0, retracted: 0, refused: parsed.refused.skillIdeas, turnedOff: 0 };
    const lessons: Array<{ id: string; importance: number; source_message_ids: string[] }> = [];
    const skillIdeas: Array<{ approvalId: string; kind: string; source_message_ids: string[] }> = [];
    const existingTexts = new Set(learned.map((item) => item.text));
    // Owner messages that are already the source of a memory learned from this conversation (by PR 1, an
    // earlier review, or this one): a lesson citing only those is not written again. Checked in code.
    const learnedSources = new Set(learned.flatMap((item) => item.sourceMessageIds));
    // What this review wrote before a restart: never written again.
    const doneSources = (kind: "lesson" | "card") => new Set(progress.done.filter((d) => d.kind === kind).flatMap((d) => d.sourceIds));
    const doneLessonSources = doneSources("lesson");
    const doneCardSources = doneSources("card");
    for (const d of progress.done) {
      if (d.kind === "lesson") lessons.push({ id: d.id, importance: 0, source_message_ids: d.sourceIds });
      else skillIdeas.push({ approvalId: d.id, kind: "resumed", source_message_ids: d.sourceIds });
    }
    let finished = false;
    const finish = (outcome: Outcome, extra: Record<string, unknown> = {}) => {
      if (finished) return;
      finished = true;
      if (lessonCounts.written) this.#deps.indexWritten(config);
      finishSessionReview(sessionKey, readIds, paths, new Date(this.#now()), carryOverIds);
      this.#record(marker!, outcome, {
        reviewId,
        ...decisionCall,
        slice: sliceCounts,
        sliceEntryIds,
        lessons,
        lessonCounts,
        helped: decision.helped,
        didnt_help: decision.didnt_help,
        skillIdeas,
        skillCounts,
        writers,
        models: { decision: answer.model, writer: writers[0]?.model },
        ...extra,
      });
    };
    // The marker gone (turning the review or learning off forgets it): the review stops and writes nothing more.
    const forgotten = () => readSessionReviewMarker(sessionKey, paths)?.inProgress?.reviewId !== reviewId;
    // Sources taken back by an edit since the review started are dropped (the marker remembers them).
    const live = (ids: readonly string[]) => {
      const retracted = new Set(readSessionReviewMarker(sessionKey, paths)?.retracted ?? []);
      return ids.filter((id) => !retracted.has(id));
    };
    const callWriter = async (input: { config: MindStoneConfig | undefined; model: string; system: string; user: string; maxTokens: number; purpose: string }): Promise<Awaited<ReturnType<BackgroundCall>> | undefined> => {
      const writerStarted = this.#now();
      try {
        const written = await this.#deps.call({ config: input.config, model: input.model, system: input.system, user: input.user, maxTokens: input.maxTokens, timeoutMs: this.#timeout(input.model, LEARNING_WRITER_TIMEOUT_MS) });
        this.#lastAnswered.set(input.model, this.#now());
        writers.push({ model: written.model, purpose: input.purpose, durationMs: this.#now() - writerStarted, usage: written.usage });
        return written;
      } catch (error) {
        const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
        this.#lastAnswered.delete(input.model);
        const pause = this.#failed();
        console.warn(`[mindstone] the session review's writer ${input.model} failed (${message}); the review ends here, and reviews pause for ${Math.round(pause / 1000)} s`);
        writers.push({ model: input.model, purpose: input.purpose, durationMs: this.#now() - writerStarted, error: message });
        finish("writer_failed", { pausedForMs: pause });
        return undefined;
      }
    };
    // Lessons: one writer call each, from the cited owner messages only.
    for (const lesson of decision.lessons) {
      if (lesson.source_message_ids.some((id) => doneLessonSources.has(id))) {
        lessonCounts.resumedDone += 1;
        continue;
      }
      if (lesson.source_message_ids.every((id) => learnedSources.has(id))) {
        lessonCounts.already_learned += 1;
        continue;
      }
      const now = this.#stillOn();
      if (forgotten()) return this.#stopForgotten(marker, reviewId, lessonCounts, skillCounts);
      if (!now.on) {
        lessonCounts.turnedOff += 1;
        continue;
      }
      const sources = live(lesson.source_message_ids);
      if (!sources.length) {
        lessonCounts.retracted += 1;
        continue;
      }
      const writer = now.writerModel ?? marker.chatModel ?? decisionModel;
      const written = await callWriter({ config: now.config, model: writer, system: SESSION_REVIEW_LESSON_WRITER_SYSTEM_PROMPT, user: sessionReviewLessonWriterPrompt(cited(sources)), maxTokens: LEARNING_WRITER_MAX_TOKENS, purpose: "session_review_lesson_writer" });
      if (!written) return;
      const text = cleanLearnedMemoryText(written.text);
      if (!text) {
        lessonCounts.writerEmpty += 1;
        continue;
      }
      if (existingTexts.has(text)) {
        lessonCounts.deduped += 1;
        continue;
      }
      // Checked again after the writer answered: the review may have been forgotten, or an edit may have taken a
      // source back meanwhile.
      if (forgotten()) return this.#stopForgotten(marker, reviewId, lessonCounts, skillCounts);
      const stillSources = live(sources);
      if (!stillSources.length) {
        lessonCounts.retracted += 1;
        continue;
      }
      try {
        const saved = writeLearnedMemory({
          config: now.config,
          paths,
          decision: { keep: "lesson", importance: lesson.importance, source_message_ids: stillSources, used_memory_ids: [], helped: null },
          text,
          sessionKey,
          conversationId: memoryConversationLabel(sessionKey),
          turnIds: stillSources.flatMap((id) => [id, ...(replyOf.get(id) ? [replyOf.get(id)!] : [])]),
          runId: marker.runId,
          agentId: marker.agentId,
          decisionModel: answer.model,
          writerModel: written.model,
          source: "session_review",
        });
        noteDone(sessionKey, reviewId, { kind: "lesson", id: saved.id, sourceIds: stillSources }, paths);
        existingTexts.add(text);
        for (const id of stillSources) learnedSources.add(id);
        lessons.push({ id: saved.id, importance: lesson.importance, source_message_ids: stillSources });
        lessonCounts.written += 1;
      } catch (error) {
        lessonCounts.writeFailed += 1;
        console.warn(`[mindstone] a session review lesson could not be written: ${error instanceof Error ? error.message : String(error)}`);
      }
    }
    // Skill ideas: drafted by the writer, validated as an agent's skill proposal is, put on Approvals.
    const store = this.#deps.approvals?.() ?? new ApprovalStore({ paths });
    for (const idea of decision.skill_ideas) {
      if (idea.source_message_ids.some((id) => doneCardSources.has(id))) {
        skillCounts.resumedDone += 1;
        continue;
      }
      const now = this.#stillOn();
      if (forgotten()) return this.#stopForgotten(marker, reviewId, lessonCounts, skillCounts);
      if (!now.on) {
        skillCounts.turnedOff += 1;
        continue;
      }
      const mine = (action: { agentId?: string }) => (action.agentId ?? "default") === marker!.agentId;
      const pending = store.pending().filter((action) => action.kind === "skill_install");
      if (pending.filter((action) => action.connectorId === SESSION_REVIEW_ORIGIN && mine(action)).length >= MAX_PENDING_COMPONENTS) {
        skillCounts.capped += 1;
        continue;
      }
      const sources = live(idea.source_message_ids);
      if (!sources.length) {
        skillCounts.retracted += 1;
        continue;
      }
      const writer = now.writerModel ?? marker.chatModel ?? decisionModel;
      const written = await callWriter({ config: now.config, model: writer, system: sessionReviewSkillWriterSystemPrompt(idea.kind), user: sessionReviewSkillWriterPrompt(cited(sources)), maxTokens: SESSION_REVIEW_SKILL_WRITER_MAX_TOKENS, purpose: "session_review_skill_writer" });
      if (!written) return;
      const draft = sessionReviewSkillDraft(written.text);
      if (!draft.ok) {
        if (draft.none) skillCounts.writerEmpty += 1;
        else skillCounts.invalid += 1;
        continue;
      }
      // The same validator as a skill the agent proposes in chat.
      const skill = parseSkillProposal(draft.draft);
      if (!skill) {
        skillCounts.invalid += 1;
        continue;
      }
      // Checked when the card is made: an installed or built-in skill, or one already waiting, keeps its id.
      // A later approval follows the normal skill rules.
      if (this.#deps.skillExists?.(now.config, skill.id) || store.pending().some((action) => action.kind === "skill_install" && action.skill?.id === skill.id)) {
        skillCounts.clash += 1;
        continue;
      }
      if (forgotten()) return this.#stopForgotten(marker, reviewId, lessonCounts, skillCounts);
      const stillSources = live(sources);
      if (!stillSources.length) {
        skillCounts.retracted += 1;
        continue;
      }
      // A card this review already made (its `done` entry may have been lost to a failed write) is not made again.
      if (store.pending().some((action) => action.sessionReview?.reviewId === reviewId && action.sessionReview.sourceMessageIds.some((id) => stillSources.includes(id)))) {
        skillCounts.resumedDone += 1;
        continue;
      }
      const card = store.propose({
        kind: "skill_install",
        connectorId: SESSION_REVIEW_ORIGIN,
        sessionKey,
        agentId: marker.agentId,
        createdAt: new Date(this.#now()).toISOString(),
        // Where it came from, shown on the card: the cited owner message ids and a short masked excerpt.
        summary: summaryText(sessionReviewSkillSummary(skill, { ownerMessageIds: stillSources, excerpt: textById.get(stillSources[0]!) })),
        skill,
        sessionReview: { reviewId, sourceMessageIds: stillSources },
      });
      noteDone(sessionKey, reviewId, { kind: "card", id: card.id, sourceIds: stillSources }, paths);
      skillIdeas.push({ approvalId: card.id, kind: idea.kind, source_message_ids: stillSources });
      skillCounts.carded += 1;
      try {
        this.#deps.appendEvent({
          sessionKey,
          agentId: marker.agentId,
          runId: marker.runId,
          source: marker.source,
          text: `approval proposed: ${card.kind} ${card.id} (from the session review)`,
          metadata: { event: "approval_proposed", approvalId: card.id, kind: card.kind, origin: SESSION_REVIEW_ORIGIN },
        });
      } catch (error) {
        console.warn(`[mindstone] the skill idea's approval could not be recorded in the transcript: ${error instanceof Error ? error.message : String(error)}`);
      }
    }
    // Every call answered: the failure streak ends.
    this.#failures = 0;
    finish("reviewed");
  }
}
