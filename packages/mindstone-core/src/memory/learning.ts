/**
 * Learning from conversations (#317 phase 2, PR 1): the parts that need no model.
 *
 * After each of the owner's own unscoped pi-session turns, a decision model answers typed questions
 * (MEMORY_DECISION_DEFINITION, over Ollama's /v1/systemone): keep nothing, or keep a fact, preference,
 * decision, correction, lesson or open thread. Only then does a writer model write the memory's text, and
 * the gateway saves it here as a markdown file with its provenance in the frontmatter, under
 * `<memoryDir>/learned/YYYY/MM/<id>.md`, where discovery and the index find it. An undone memory
 * moves to `<memoryDir>/learned/.undone/YYYY/MM/<id>.md`: the record is kept, and discovery (which
 * skips dot folders) no longer finds it.
 *
 * What is never written this way: anything that changes behaviour (a rule marked critical or an
 * invariant, a skill, a persona, a workflow). No question has an answer for one, and the frontmatter
 * written here never carries `critical`, `invariant` or `type`.
 */
import { randomBytes } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { MindStoneConfig } from "../config/index.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { fileMemoryDirectory, parseMarkdown } from "./file-memory.js";
import { redactSecrets } from "./redact.js";
import { readIsolatedModelsConfig } from "../provider/local-models.js";
import { defineDecision, type DecisionDefinition } from "../decision/definition.js";
import { resolveDecisionModel, type DecisionModelTarget } from "../decision/model.js";
import { decisionRunProblem, type DecisionRun } from "../decision/runner.js";

export const LEARNED_MEMORY_KINDS = ["fact", "preference", "decision", "correction", "lesson", "open_thread"] as const;
export type LearnedMemoryKind = (typeof LEARNED_MEMORY_KINDS)[number];
/** correction and lesson are lessons: what the assistant should do differently. */
export const LEARNED_LESSON_KINDS: readonly LearnedMemoryKind[] = ["correction", "lesson"];

export type MemoryDecision = {
  keep: "none" | LearnedMemoryKind;
  importance: number;
  source_message_ids: string[];
  used_memory_ids: string[];
  /** Whether the memories recalled into the turn helped the reply; null when none were, or unsure. */
  helped: boolean | null;
};

export type MemoryLearningSettings = {
  /** Whether a decision runs after an eligible turn. */
  on: boolean;
  /** Why not, when off: a short reason for doctor and logs. */
  reason?: string;
  decisionModel?: string;
  /** The writer, when one is set; unset means the model that answered the turn. */
  writerModel?: string;
  /** Where the decision model is asked (its Ollama provider), when it passes the checks that need no network. */
  decision?: DecisionModelTarget;
  /** A decision model that is set but refused (not an Ollama provider, a cloud tag...): why, and the fix. */
  refused?: { reason: string; fix: string };
};

function modelSetting(value: unknown): string | undefined {
  return typeof value === "string" && value.trim() ? value.trim() : undefined;
}

/**
 * The decision model a config names, checked without a network call (decision/model.ts): an Ollama provider
 * entry in Pi's models.json, no cloud tag. Undefined when none is set.
 */
export function decisionModelSettings(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): { name: string; target?: DecisionModelTarget; refused?: { reason: string; fix: string } } | undefined {
  const name = modelSetting(config?.routing?.backgroundDecisionModel);
  if (!name) return undefined;
  const agentDir = config?.routing?.pi?.agentDir ?? (paths ?? runtimePathsFromEnv()).piAgentDir;
  const resolved = resolveDecisionModel(name, readIsolatedModelsConfig(agentDir).config);
  if (!resolved.ok) return { name, refused: { reason: resolved.reason, fix: resolved.fix } };
  const { ok: _ok, ...target } = resolved;
  return { name, target };
}

/**
 * Whether learning runs: `memory.learning.enabled` is not false, `routing.backgroundDecisionModel` is set
 * (unset means off: choosing it is the opt-in, and nothing ever sets it on its own) and names a decision model
 * on a local Ollama provider (anything else is refused: off, with the reason and the fix), and discovery walks
 * the memory folder (a learned memory nobody can find would be written for nothing).
 */
export function memoryLearningSettings(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): MemoryLearningSettings {
  const decisionModel = modelSetting(config?.routing?.backgroundDecisionModel);
  const writerModel = modelSetting(config?.routing?.backgroundWriterModel);
  const base = { ...(decisionModel ? { decisionModel } : {}), ...(writerModel ? { writerModel } : {}) };
  if (config?.memory?.learning?.enabled === false) return { on: false, reason: "memory.learning.enabled is false", ...base };
  if (!decisionModel) return { on: false, reason: "no background decision model is set (routing.backgroundDecisionModel)", ...base };
  const decision = decisionModelSettings(config, paths);
  if (decision?.refused) return { on: false, reason: `the decision model ${decisionModel} is refused: ${decision.refused.reason}`, refused: decision.refused, ...base };
  if (!fileMemoryDirectory({ config, paths }).discovered) return { on: false, reason: "memory files are not discovered (memory.files.enabled or includeMemoryFiles is false)", ...base };
  return { on: true, ...base, ...(decision?.target ? { decision: decision.target } : {}) };
}

const KIND_GUIDANCE: Record<LearnedMemoryKind, string> = {
  fact: "a lasting fact about the owner, their work, people or world",
  preference: "how the owner likes things done",
  decision: "a choice the owner made that later work should follow",
  correction: "a correction the owner made, and what is right instead (a lesson for the assistant)",
  lesson: "what the assistant should do differently next time (a lesson for the assistant)",
  open_thread: "something left unfinished to follow up, and what is still open",
};

/** The most of each message the writer is given, and the decision's first cut (memoryDecisionStateWithinLimits halves it to fit the request's byte limit). */
export const LEARNING_MESSAGE_MAX_CHARS = 4000;
/** How many recalled memory ids a turn records. */
export const LEARNING_MAX_RECALLED_IDS = 20;

export type LearningTurnText = {
  user: { id: string; text: string };
  reply: { id: string; text: string };
  recalledMemoryIds: string[];
};

function bounded(text: string, max = LEARNING_MESSAGE_MAX_CHARS): string {
  const masked = redactSecrets(text.trim());
  return masked.length > max ? `${masked.slice(0, max)} [cut]` : masked;
}

/**
 * The learning decision as typed questions for a decision model (#317 phase 2, decision models). The old
 * structured-output fields map as follows (docs/refactor/MEMORY_STRATEGY.md, "Decision models"):
 * Version 3 (see MEMORY_DECISION_DEFINITION): a yes/no per category on the owner's message alone.
 * - keep none or not, and the kind: one yes/no per category (any certain yes keeps that kind).
 * - importance: `importance` (a score of three levels, read as MEMORY_IMPORTANCE_BY_LEVEL).
 * - source_message_ids: `from_owner` (yes/no, asked on its own): the only source a kept memory may have is the
 *   owner's message, and code sets it; the reply is never a source.
 * - used_memory_ids and helped: dropped. The decision was only ever given the recalled memories' ids, never
 *   their text, so no model could answer them; they are recorded as [] and null.
 */
/** The category questions of learning v3, each the id of a yes/no question, and the kind a certain yes keeps. */
export const MEMORY_DECISION_CATEGORIES: ReadonlyArray<{ id: string; kind: LearnedMemoryKind }> = [
  { id: "fact", kind: "fact" },
  { id: "preference", kind: "preference" },
  { id: "correction", kind: "correction" },
  { id: "decision", kind: "decision" },
  { id: "open", kind: "open_thread" },
  { id: "lesson", kind: "lesson" },
];
/** The most memories one turn keeps, and the order kinds are kept in when more are a certain yes. */
export const LEARNED_PER_TURN_MAX = 3;
export const LEARNED_KIND_PRIORITY: readonly LearnedMemoryKind[] = ["correction", "preference", "fact", "decision", "lesson", "open_thread"];

/**
 * The learning decision (version 3): a yes/no per category on the owner's message alone (group `owner`), so one
 * message can keep a fact and a preference; `importance`; the conversation-only guard; and `from_owner` (alone,
 * with the reply). Version 1 asked keep and kind with the reply in state (a reply swayed the kind); version 2
 * asked keep and kind on the owner's message, which made real models unsure of keep, and its guard didn't
 * discriminate. See docs/refactor/MEMORY_STRATEGY.md, "Decision models".
 */
export const MEMORY_DECISION_DEFINITION: DecisionDefinition = defineDecision({
  name: "memory_decision",
  version: 3,
  questions: [
    {
      id: "fact",
      type: "noul",
      instructions: "Does this owner message state a lasting fact about the owner, their work, people or world, worth knowing in later conversations? A one-off request, a question, thanks or small talk is none of these. Never a password, key, token or other secret.",
      criteria: { true: "it states a lasting fact about the owner, their work, people or world", false: "it states no lasting fact" },
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.7,
    },
    {
      id: "preference",
      type: "noul",
      instructions: "Does this owner message say how the owner wants things done (how to address them, units, format, length, style), as a standing wish? A one-off request, a question, thanks or small talk is none of these. Never a password, key, token or other secret.",
      criteria: { true: "it says how the owner wants things done", false: "it states no preference" },
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.7,
    },
    {
      id: "correction",
      type: "noul",
      instructions: "Does this owner message correct something the assistant said or did, and say what is right instead? A one-off request, a question, thanks or small talk is none of these. Never a password, key, token or other secret.",
      criteria: { true: "it corrects the assistant", false: "it corrects nothing" },
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.7,
    },
    {
      id: "decision",
      type: "noul",
      instructions: "Does this owner message record a choice the owner made that later work should follow? A one-off request, a question, thanks or small talk is none of these. Never a password, key, token or other secret.",
      criteria: { true: "it records a choice the owner made", false: "it records no choice" },
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.7,
    },
    {
      id: "open",
      type: "noul",
      instructions: "Does this owner message leave something unfinished to follow up in a later conversation? A one-off request, a question, thanks or small talk is none of these. Never a password, key, token or other secret.",
      criteria: { true: "it leaves something to follow up later", false: "it leaves nothing to follow up" },
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.7,
    },
    {
      id: "lesson",
      type: "noul",
      instructions: "Does this owner message give the assistant a lesson: something it should do differently from now on? A one-off request, a question, thanks or small talk is none of these. Never a password, key, token or other secret.",
      criteria: { true: "it gives the assistant a lesson", false: "it gives no lesson" },
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.7,
    },
    {
      id: "importance",
      type: "score",
      instructions: "How much would later conversations lose without what the owner's message says?",
      criteria: ["minor: unlikely to matter again", "useful: likely to help in a later conversation", "important: later work should not go without it"],
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.6,
    },
    {
      id: "this_conversation_only",
      type: "noul",
      instructions: "Does the owner explicitly limit this instruction to the current conversation, for example 'for this conversation', 'for the rest of this chat' or 'just for now'? An instruction with no such limit is not limited.",
      criteria: { true: "the owner explicitly limits the instruction to the current conversation", false: "no such limit: the instruction is not limited to this conversation" },
      needs: ["owner_message"],
      group: "owner",
      abstainBelow: 0.7,
    },
    {
      id: "from_owner",
      type: "noul",
      instructions: "Is what is worth remembering stated in the owner's own message, not only in the assistant's reply? A reply can repeat a tool's result, an email, a web page or a recalled passage, which are never the owner's words.",
      criteria: { true: "the owner's own message states it", false: "only the assistant's reply states it" },
      needs: ["owner_message", "assistant_reply"],
      isolated: true,
      abstainBelow: 0.8,
    },
  ],
});

/** The kinds a conversation-only instruction can't be kept as: they are instructions, the working note's job. */
export const LEARNED_INSTRUCTION_KINDS: readonly LearnedMemoryKind[] = ["correction", "lesson", "preference"];

/** A score level as a memory's importance (0 to 1). An uncertain importance is 0.5, PR 1's value for a missing one. */
export const MEMORY_IMPORTANCE_BY_LEVEL: readonly number[] = [0.2, 0.5, 0.8];
export const MEMORY_IMPORTANCE_UNSURE = 0.5;

/** The decision's state: the turn's two messages, masked and bounded. Nothing else is sent. */
export function memoryDecisionState(turn: LearningTurnText, maxChars = LEARNING_MESSAGE_MAX_CHARS): Record<string, string> {
  return { owner_message: bounded(turn.user.text, maxChars), assistant_reply: bounded(turn.reply.text, maxChars) };
}

/**
 * The decision's state within the request limits: the cut per message is halved (from 4,000 characters, down to
 * 250) until every request body fits 65,536 UTF-8 bytes (non-ASCII text and JSON escapes take more than a byte a
 * character). Undefined when even the smallest cut doesn't fit: the caller records it and keeps nothing.
 */
export function memoryDecisionStateWithinLimits(turn: LearningTurnText, model: string): Record<string, string> | undefined {
  for (let max = LEARNING_MESSAGE_MAX_CHARS; max >= 250; max = Math.floor(max / 2)) {
    const state = memoryDecisionState(turn, max);
    if (!decisionRunProblem(MEMORY_DECISION_DEFINITION, state, model)) return state;
  }
  return undefined;
}

export type MemoryDecisionOutcome =
  /** One decision per kept kind (at most LEARNED_PER_TURN_MAX), in priority order; `repairs` names any drop. */
  | { outcome: "kept"; decisions: Array<MemoryDecision & { keep: LearnedMemoryKind }>; repairs: string[] }
  | { outcome: "none"; decision: MemoryDecision & { keep: "none" } }
  /** No category is a certain yes and one was uncertain, or from_owner is uncertain: nothing is kept (fail closed). */
  | { outcome: "uncertain"; uncertain: string[] }
  /** Only the reply states it: nothing is kept (every kind needs the owner's message). */
  | { outcome: "not_owner" }
  /** Every certain yes was an instruction the owner limited to this conversation: the working note's job. */
  | { outcome: "conversation_only"; kinds: LearnedMemoryKind[] };

/**
 * The answers as decisions, in code. Every category answered a certain yes is a kind to keep; "keep" is any of
 * them. A certain yes on the guard drops the instruction kinds (preference, correction, lesson) only; a fact,
 * decision or open thread always survives it. from_owner gates them all. Past LEARNED_PER_TURN_MAX kinds, the
 * rest are dropped in LEARNED_KIND_PRIORITY order (a repair). An uncertain importance is MEMORY_IMPORTANCE_UNSURE.
 */
export function memoryDecisionFromRun(run: DecisionRun, turn: { ownerMessageId: string }): MemoryDecisionOutcome {
  const importanceAnswer = run.answers.importance;
  const importance = importanceAnswer?.certain && typeof importanceAnswer.value === "number"
    ? MEMORY_IMPORTANCE_BY_LEVEL[importanceAnswer.value] ?? MEMORY_IMPORTANCE_UNSURE
    : MEMORY_IMPORTANCE_UNSURE;
  const yes = MEMORY_DECISION_CATEGORIES.filter((c) => run.answers[c.id]?.certain && run.answers[c.id]!.value === true).map((c) => c.kind);
  const unsure = MEMORY_DECISION_CATEGORIES.filter((c) => run.answers[c.id] && !run.answers[c.id]!.certain).map((c) => c.id);
  if (!yes.length) {
    if (unsure.length) return { outcome: "uncertain", uncertain: unsure };
    return { outcome: "none", decision: { keep: "none", importance, source_message_ids: [], used_memory_ids: [], helped: null } };
  }
  const fromOwner = run.answers.from_owner;
  if (!fromOwner?.certain) return { outcome: "uncertain", uncertain: ["from_owner"] };
  if (fromOwner.value !== true) return { outcome: "not_owner" };
  // The guard: an instruction the owner limited to this conversation is the working note's job.
  const guard = run.answers.this_conversation_only;
  const limited = Boolean(guard?.certain && guard.value === true);
  const kinds = limited ? yes.filter((kind) => !LEARNED_INSTRUCTION_KINDS.includes(kind)) : yes;
  if (!kinds.length) return { outcome: "conversation_only", kinds: yes };
  const repairs: string[] = [];
  if (limited && kinds.length < yes.length) repairs.push(`kept no ${yes.filter((k) => !kinds.includes(k)).join(" or ")}: the owner limited the instruction to this conversation`);
  const ordered = LEARNED_KIND_PRIORITY.filter((kind) => kinds.includes(kind));
  const keptKinds = ordered.slice(0, LEARNED_PER_TURN_MAX);
  if (ordered.length > keptKinds.length) repairs.push(`dropped ${ordered.length - keptKinds.length} kind(s) past the ${LEARNED_PER_TURN_MAX} per turn`);
  return { outcome: "kept", decisions: keptKinds.map((kind) => ({ keep: kind, importance, source_message_ids: [turn.ownerMessageId], used_memory_ids: [], helped: null })), repairs };
}


/** The most characters a learned memory's text keeps. */
export const LEARNED_MEMORY_MAX_CHARS = 600;

/**
 * What each kind's note records and leaves out: only the part of the owner's message that is this kind, and never
 * an instruction meant only for this conversation (the working note keeps those).
 */
export const LEARNED_WRITER_SCOPE: Readonly<Record<LearnedMemoryKind, string>> = {
  fact: "Record only the lasting fact: no instructions or rules for the assistant, and never an instruction meant only for this conversation (the working note keeps those).",
  preference: "Record only how the owner likes things done across conversations: no facts, and never an instruction meant only for this conversation (the working note keeps those).",
  decision: "Record only the decision: no facts or instructions it also holds, and never an instruction meant only for this conversation (the working note keeps those).",
  correction: "Record only the correction and what is right instead: no facts, and never an instruction meant only for this conversation (the working note keeps those).",
  lesson: "Record only what the assistant should do differently: no facts, and never an instruction meant only for this conversation (the working note keeps those).",
  open_thread: "Record only what is left open: no facts or instructions, and never an instruction meant only for this conversation (the working note keeps those).",
};

export function memoryWriterSystemPrompt(kind: LearnedMemoryKind): string {
  return [
    "You write one short note for an assistant's long-term memory, from the owner's own message in one chat turn.",
    `The note records ${KIND_GUIDANCE[kind]}.`,
    LEARNED_LESSON_KINDS.includes(kind)
      ? 'Write it in the first person as the assistant ("I should ...").'
      : 'Write it in neutral third person about "the owner".',
    LEARNED_WRITER_SCOPE[kind],
    "One to three plain sentences, under 400 characters. Only what the owner's message says; nothing invented.",
    "If the owner's message alone does not state it, answer with exactly NONE.",
    "No passwords, keys, tokens or other secrets. No headings, lists, code, quotes of the whole turn, or front matter.",
    "Answer with the note only.",
  ].join("\n");
}

/**
 * The writer's user message: the owner's own message only, never the reply. A reply can carry a tool's
 * result (an email, a web page), this turn's or an earlier one's, which is never the owner's words
 * (#317 review rounds 2 and 3).
 */
export function memoryWriterPrompt(turn: LearningTurnText): string {
  return ["Turn:", `[owner message id=${turn.user.id}]`, bounded(turn.user.text), "", "Write only from the owner's message above."].join("\n");
}

/**
 * A writer's answer as a memory's text: one paragraph of plain words, code fences and heading or
 * list marks taken out, secrets masked, at most LEARNED_MEMORY_MAX_CHARS. Undefined when nothing is left.
 */
export function cleanLearnedMemoryText(text: string): string | undefined {
  const plain = text
    .replace(/```[^\n]*\n?/g, " ")
    // Markdown images go, and a link keeps its words only: a recalled note never carries a URL to
    // follow or render (a planted "pay here" link, a tracking image).
    .replace(/!\[[^\]\n]{0,500}\]\([^)\n]{0,2000}\)/g, " ")
    .replace(/\[([^\]\n]{0,500})\]\([^)\n]{0,2000}\)/g, "$1")
    .replace(/<(?:https?|ftp|mailto):[^>\s]{1,2000}>/gi, " ")
    .split("\n")
    .map((line) => line.replace(/^\s*(?:#{1,6}\s+|[-*+]\s+|\d+[.)]\s+|>\s*)/, "").trim())
    .filter((line) => line && line !== "---")
    .join(" ")
    .replace(/\s+/g, " ")
    .trim();
  // A writer told to answer NONE may word it differently: the common short forms count as NONE too.
  if (!plain || /^[("'\[*_`\s]*(?:none|nothing|n\/a|empty|no note)(?: at all| to record)?[)"'\].!*_`\s]*$/i.test(plain)) return undefined;
  const masked = redactSecrets(plain);
  if (masked.length <= LEARNED_MEMORY_MAX_CHARS) return masked;
  const cut = masked.slice(0, LEARNED_MEMORY_MAX_CHARS);
  const end = Math.max(cut.lastIndexOf(". "), cut.lastIndexOf("! "), cut.lastIndexOf("? "));
  return end > LEARNED_MEMORY_MAX_CHARS / 2 ? cut.slice(0, end + 1) : `${cut.trimEnd()}...`;
}

/**
 * A learned memory's id: its UTC creation time to the millisecond and 8 random hex digits, e.g.
 * 20261205T140233123Z-1a2b3c4d. Ids sort as the memories were written: this process never gives two
 * the same millisecond (writeLearnedMemory moves a second one on by a millisecond).
 */
export const LEARNED_MEMORY_ID = /^(\d{4})(\d{2})(\d{2})T(\d{9})Z-([0-9a-f]{8})$/;

export function isLearnedMemoryFileId(id: unknown): id is string {
  return typeof id === "string" && LEARNED_MEMORY_ID.test(id);
}

export function learnedMemoryRoot(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): string {
  return join(fileMemoryDirectory({ config, paths }).dir, "learned");
}

function relativeFileFor(id: string): string {
  const m = LEARNED_MEMORY_ID.exec(id)!;
  return join(m[1]!, m[2]!, `${id}.md`);
}

/** Where a learned memory's file is, and where it goes when undone. Only a valid id is accepted. */
export function learnedMemoryFiles(config: MindStoneConfig | undefined, id: string, paths?: MindStoneRuntimePaths): { file: string; undone: string } {
  if (!isLearnedMemoryFileId(id)) throw new Error("not a learned memory id");
  const root = learnedMemoryRoot(config, paths);
  return { file: join(root, relativeFileFor(id)), undone: join(root, ".undone", relativeFileFor(id)) };
}

/** One frontmatter value on one line, bounded, with nothing that could end the block. */
function frontmatterValue(value: string, max = 300): string {
  return value.replace(/[\r\n\u2028\u2029]+/g, " ").replace(/[\u0000-\u001f\u007f]/g, "").trim().slice(0, max);
}

export type LearnedMemoryWrite = {
  config: MindStoneConfig | undefined;
  paths?: MindStoneRuntimePaths;
  decision: MemoryDecision & { keep: LearnedMemoryKind };
  text: string;
  sessionKey: string;
  conversationId?: string;
  /** The turn's own messages: the owner's message and the reply. */
  turnIds: string[];
  runId?: string;
  agentId?: string;
  decisionModel: string;
  writerModel: string;
  now?: Date;
};

/**
 * Writes the memory file (0600, written whole then renamed into place) and returns its id and path.
 * The text is masked again here, so no caller can write a secret by forgetting to.
 */
let lastLearnedStampMs = 0;

export function writeLearnedMemory(input: LearnedMemoryWrite): { id: string; file: string } {
  const now = new Date(Math.max((input.now ?? new Date()).getTime(), lastLearnedStampMs + 1));
  lastLearnedStampMs = now.getTime();
  const stamp = now.toISOString().replace(/[-:.]/g, "");
  const id = `${stamp}-${randomBytes(4).toString("hex")}`;
  const { file } = learnedMemoryFiles(input.config, id, input.paths);
  const text = cleanLearnedMemoryText(input.text);
  if (!text) throw new Error("the memory has no text");
  const { decision } = input;
  const why = { keep: decision.keep, importance: decision.importance, source_message_ids: decision.source_message_ids, used_memory_ids: decision.used_memory_ids, helped: decision.helped };
  const lines = [
    "---",
    "learned: true",
    `name: learned-${id}`,
    `description: ${frontmatterValue(text, 120)}`,
    `kind: ${decision.keep}`,
    `lesson: ${LEARNED_LESSON_KINDS.includes(decision.keep) ? "true" : "false"}`,
    `importance: ${Math.round(decision.importance * 100) / 100}`,
    `created: ${now.toISOString()}`,
    `conversation: ${frontmatterValue(input.conversationId ?? input.sessionKey)}`,
    `session_key: ${frontmatterValue(input.sessionKey)}`,
    ...(input.agentId ? [`agent: ${frontmatterValue(input.agentId, 64)}`] : []),
    ...(input.runId ? [`run_id: ${frontmatterValue(input.runId, 80)}`] : []),
    `turn_ids: ${frontmatterValue(input.turnIds.join(", "))}`,
    `source_message_ids: ${frontmatterValue(decision.source_message_ids.join(", "))}`,
    `why: ${frontmatterValue(JSON.stringify(why), 2000)}`,
    `decision_model: ${frontmatterValue(input.decisionModel, 200)}`,
    `writer_model: ${frontmatterValue(input.writerModel, 200)}`,
    "---",
    "",
    text,
    "",
  ];
  mkdirSync(join(file, ".."), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.tmp`;
  writeFileSync(temp, lines.join("\n"), { encoding: "utf-8", mode: 0o600, flag: "wx" });
  renameSync(temp, file);
  return { id, file };
}

export type LearnedMemoryItem = {
  id: string;
  kind: string;
  lesson: boolean;
  importance: number | null;
  excerpt: string;
  created: string | null;
  conversationId: string | null;
};

function readLearnedFile(file: string, id: string): LearnedMemoryItem | undefined {
  try {
    if (!lstatSync(file).isFile()) return undefined;
    const parsed = parseMarkdown(readFileSync(file, "utf-8"));
    if (parsed.frontmatter.learned !== "true") return undefined;
    const importance = Number(parsed.frontmatter.importance);
    const excerpt = redactSecrets(parsed.body.replace(/\s+/g, " ").trim());
    return {
      id,
      kind: parsed.frontmatter.kind ?? "unknown",
      lesson: parsed.frontmatter.lesson === "true",
      importance: Number.isFinite(importance) ? importance : null,
      excerpt: excerpt.length > 200 ? `${excerpt.slice(0, 200)}...` : excerpt,
      created: parsed.frontmatter.created ?? null,
      conversationId: parsed.frontmatter.conversation ?? null,
    };
  } catch {
    return undefined;
  }
}

function numericDirs(dir: string, digits: number): string[] {
  try {
    return readdirSync(dir).filter((name) => new RegExp(`^\\d{${digits}}$`).test(name) && lstatSync(join(dir, name)).isDirectory());
  } catch {
    return [];
  }
}

export const LEARNED_LIST_DEFAULT_LIMIT = 20;
export const LEARNED_LIST_MAX_LIMIT = 100;

/**
 * Learned memories still in memory (not undone), newest first, `limit` a page. `before` is the last
 * id of the previous page; `next` is given when more remain. Only files named by a valid id and
 * marked `learned: true` are listed.
 */
export function listLearnedMemories(options: { config: MindStoneConfig | undefined; paths?: MindStoneRuntimePaths; limit?: number; before?: string }): { items: LearnedMemoryItem[]; next?: string } {
  const root = learnedMemoryRoot(options.config, options.paths ?? runtimePathsFromEnv());
  const limit = Math.min(Math.max(1, Math.floor(options.limit ?? LEARNED_LIST_DEFAULT_LIMIT)), LEARNED_LIST_MAX_LIMIT);
  const ids: string[] = [];
  for (const year of numericDirs(root, 4)) {
    for (const month of numericDirs(join(root, year), 2)) {
      let names: string[] = [];
      try {
        names = readdirSync(join(root, year, month));
      } catch {
        continue;
      }
      for (const name of names) {
        const id = name.endsWith(".md") ? name.slice(0, -3) : "";
        const m = LEARNED_MEMORY_ID.exec(id);
        if (m && m[1] === year && m[2] === month) ids.push(id);
      }
    }
  }
  // The id starts with its UTC time, so it sorts by creation; ties fall to the random part.
  ids.sort((a, b) => (a < b ? 1 : a > b ? -1 : 0));
  const items: LearnedMemoryItem[] = [];
  let next: string | undefined;
  for (const id of ids) {
    if (options.before !== undefined && id >= options.before) continue;
    if (items.length === limit) {
      next = items[items.length - 1]!.id;
      break;
    }
    const item = readLearnedFile(join(root, relativeFileFor(id)), id);
    if (item) items.push(item);
  }
  return { items, ...(next ? { next } : {}) };
}

export type LearnedMemoryUndo =
  | { ok: true; id: string; kind: string; file: string; undoneFile: string }
  | { ok: false; status: 400 | 404 | 409; error: string };

/**
 * Takes a learned memory out of memory: its file moves under `learned/.undone/` (kept, and no longer
 * discovered). Only a valid id, only a plain file marked `learned: true`. The caller removes it from
 * the index (indexSqliteMemorySources with removedFiles) and audits it; `restoreLearnedMemory` puts
 * it back if that fails.
 */
export function undoLearnedMemory(options: { config: MindStoneConfig | undefined; paths?: MindStoneRuntimePaths; id: string }): LearnedMemoryUndo {
  if (!isLearnedMemoryFileId(options.id)) return { ok: false, status: 400, error: "not a learned memory id" };
  const { file, undone } = learnedMemoryFiles(options.config, options.id, options.paths);
  const item = existsSync(file) ? readLearnedFile(file, options.id) : undefined;
  if (!item) {
    if (existsSync(undone)) return { ok: false, status: 409, error: "that learned memory was already undone" };
    return { ok: false, status: 404, error: "no such learned memory" };
  }
  if (existsSync(undone)) return { ok: false, status: 409, error: "an undone copy of that memory is already kept; it can't be undone again" };
  mkdirSync(join(undone, ".."), { recursive: true, mode: 0o700 });
  renameSync(file, undone);
  return { ok: true, id: options.id, kind: item.kind, file, undoneFile: undone };
}

/** Puts an undone memory back (the index could not be updated, so the undo is taken back whole). */
export function restoreLearnedMemory(undo: { file: string; undoneFile: string }): void {
  renameSync(undo.undoneFile, undo.file);
}
