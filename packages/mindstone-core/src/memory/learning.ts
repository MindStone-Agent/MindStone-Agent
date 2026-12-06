/**
 * Learning from conversations (#317 phase 2, PR 1): the parts that need no model.
 *
 * After each of the owner's own unscoped pi-session turns, a decision model answers in structured
 * output only (MEMORY_DECISION_SCHEMA): keep nothing, or keep a fact, preference, decision,
 * correction, lesson or open thread. Only then does a writer model write the memory's text, and
 * the gateway saves it here as a markdown file with its provenance in the frontmatter, under
 * `<memoryDir>/learned/YYYY/MM/<id>.md`, where discovery and the index find it. An undone memory
 * moves to `<memoryDir>/learned/.undone/YYYY/MM/<id>.md`: the record is kept, and discovery (which
 * skips dot folders) no longer finds it.
 *
 * What is never written this way: anything that changes behaviour (a rule marked critical or an
 * invariant, a skill, a persona, a workflow). The schema has no slot for one, and the frontmatter
 * written here never carries `critical`, `invariant` or `type`.
 */
import { randomBytes } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { MindStoneConfig } from "../config/index.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { fileMemoryDirectory, parseMarkdown } from "./file-memory.js";
import { redactSecrets } from "./redact.js";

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
};

function modelSetting(value: unknown): string | undefined {
  return typeof value === "string" && value.trim() ? value.trim() : undefined;
}

/**
 * Whether learning runs: `memory.learning.enabled` is not false, `routing.backgroundDecisionModel`
 * is set (unset means off: choosing it is the opt-in), and discovery walks the memory folder (a
 * learned memory nobody can find would be written for nothing).
 */
export function memoryLearningSettings(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): MemoryLearningSettings {
  const decisionModel = modelSetting(config?.routing?.backgroundDecisionModel);
  const writerModel = modelSetting(config?.routing?.backgroundWriterModel);
  const base = { ...(decisionModel ? { decisionModel } : {}), ...(writerModel ? { writerModel } : {}) };
  if (config?.memory?.learning?.enabled === false) return { on: false, reason: "memory.learning.enabled is false", ...base };
  if (!decisionModel) return { on: false, reason: "no background decision model is set (routing.backgroundDecisionModel)", ...base };
  if (!fileMemoryDirectory({ config, paths }).discovered) return { on: false, reason: "memory files are not discovered (memory.files.enabled or includeMemoryFiles is false)", ...base };
  return { on: true, ...base };
}

/** The decision's JSON schema: what a provider's structured output is held to, and what parseMemoryDecision checks. */
export const MEMORY_DECISION_SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["keep", "importance", "source_message_ids", "used_memory_ids", "helped"],
  properties: {
    keep: { type: "string", enum: ["none", ...LEARNED_MEMORY_KINDS] },
    importance: { type: "number", minimum: 0, maximum: 1 },
    source_message_ids: { type: "array", items: { type: "string" } },
    used_memory_ids: { type: "array", items: { type: "string" } },
    helped: { type: ["boolean", "null"] },
  },
} as const;

export const MEMORY_DECISION_SYSTEM_PROMPT = [
  "You decide whether one chat turn between the owner and their assistant holds something worth remembering in later conversations.",
  "Answer with exactly one JSON object and nothing else: no prose, no explanation, no code fence.",
  'The object has these fields: {"keep": "none" | "fact" | "preference" | "decision" | "correction" | "lesson" | "open_thread", "importance": a number from 0 to 1, "source_message_ids": [message ids], "used_memory_ids": [memory ids], "helped": true | false | null}.',
  "keep:",
  '- "fact": a lasting fact about the owner, their work, people or world.',
  '- "preference": how the owner likes things done.',
  '- "decision": a choice the owner made that later work should follow.',
  '- "correction": the owner corrected something the assistant said or did.',
  '- "lesson": something the assistant should do differently next time.',
  '- "open_thread": something left unfinished to follow up later.',
  '- "none": small talk, a one-off request, something that matters only in this chat, or anything already in the recalled memories. Most turns are "none".',
  "Never keep a password, key, token or other secret.",
  "source_message_ids: the ids of the turn's messages the memory comes from, only ids listed under Turn.",
  "used_memory_ids: the ids listed under Recalled memories that the reply relied on; [] when none.",
  "helped: whether the recalled memories helped the reply; null when none were recalled or you can't tell.",
].join("\n");

/** How much of each message the decision and the writer are given. */
export const LEARNING_MESSAGE_MAX_CHARS = 4000;
/** How many recalled memory ids the decision is given. */
export const LEARNING_MAX_RECALLED_IDS = 20;

export type LearningTurnText = {
  user: { id: string; text: string };
  reply: { id: string; text: string };
  recalledMemoryIds: string[];
};

function bounded(text: string): string {
  const masked = redactSecrets(text.trim());
  return masked.length > LEARNING_MESSAGE_MAX_CHARS ? `${masked.slice(0, LEARNING_MESSAGE_MAX_CHARS)} [cut]` : masked;
}

function turnBlock(turn: LearningTurnText): string {
  return [
    "Turn:",
    `[owner message id=${turn.user.id}]`,
    bounded(turn.user.text),
    `[assistant reply id=${turn.reply.id}]`,
    bounded(turn.reply.text),
  ].join("\n");
}

/** The decision's user message: the turn (masked, bounded) and the recalled memories' ids only. */
export function memoryDecisionPrompt(turn: LearningTurnText): string {
  const ids = [...new Set(turn.recalledMemoryIds)].slice(0, LEARNING_MAX_RECALLED_IDS);
  return [turnBlock(turn), "", "Recalled memories (ids only):", ...(ids.length ? ids.map((id) => `- ${id}`) : ["(none)"])].join("\n");
}

/** The first balanced JSON object in a model's answer (a code fence or words around it are tolerated). */
function firstJsonObject(text: string): string | undefined {
  const start = text.indexOf("{");
  if (start < 0) return undefined;
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = start; i < text.length; i += 1) {
    const c = text[i];
    if (inString) {
      if (escaped) escaped = false;
      else if (c === "\\") escaped = true;
      else if (c === '"') inString = false;
      continue;
    }
    if (c === '"') inString = true;
    else if (c === "{") depth += 1;
    else if (c === "}") {
      depth -= 1;
      if (depth === 0) return text.slice(start, i + 1);
    }
  }
  return undefined;
}


export type MemoryDecisionParse = { ok: true; decision: MemoryDecision; repairs: string[] } | { ok: false; error: string };

/**
 * Lenient to find, strict only where a write must be trusted. The first JSON object in the answer.
 * Refused (the caller keeps nothing): no object, an array, unparseable JSON, a `keep` outside the
 * allowed values, `source_message_ids` that is present but isn't a list of strings, and a kept memory whose sources
 * don't name the owner's message. Repaired (a missing or null source list is [], so only `keep: none` passes), and listed in `repairs` by name and count only: unknown
 * source or memory ids are dropped, a bad or missing `used_memory_ids` is [], a bad `helped` is null,
 * a missing or non-number `importance` is 0.5 and one outside 0..1 is clamped, and fields the schema
 * doesn't have are ignored. One bad optional field no longer loses a clear fact (#317 UAT). The error
 * names what failed, never the answer's text.
 */
export function parseMemoryDecision(text: string, allowed: { messageIds: string[]; memoryIds: string[]; ownerMessageId?: string }): MemoryDecisionParse {
  // A list of decisions is not a decision, even with one object in it.
  if (text.replace(/```[a-z]*\s*/gi, "").trimStart().startsWith("[")) return { ok: false, error: "the answer is a JSON array, not one object" };
  const raw = firstJsonObject(text);
  if (!raw) return { ok: false, error: "no JSON object in the answer" };
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return { ok: false, error: "the answer's JSON does not parse" };
  }
  if (!value || typeof value !== "object" || Array.isArray(value)) return { ok: false, error: "the answer is not a JSON object" };
  const record = value as Record<string, unknown>;
  const repairs: string[] = [];
  const fields = Object.keys(MEMORY_DECISION_SCHEMA.properties);
  const extra = Object.keys(record).filter((key) => !fields.includes(key));
  if (extra.length) repairs.push(`ignored ${extra.length} field(s) the schema doesn't have`);
  const keep = record.keep;
  if (typeof keep !== "string" || !(MEMORY_DECISION_SCHEMA.properties.keep.enum as readonly string[]).includes(keep)) return { ok: false, error: "keep is not one of the allowed values" };
  let importance = record.importance;
  if (typeof importance !== "number" || !Number.isFinite(importance)) {
    repairs.push("importance was missing or not a number; 0.5 used");
    importance = 0.5;
  } else if (importance < 0 || importance > 1) {
    repairs.push("importance was outside 0 to 1; clamped");
    importance = Math.min(1, Math.max(0, importance));
  }
  let sourceList = record.source_message_ids;
  if (sourceList === undefined || sourceList === null) {
    // Only a `keep: none` survives this: a kept memory with no sources is refused below.
    repairs.push("source_message_ids was missing; [] used");
    sourceList = [];
  }
  if (!Array.isArray(sourceList) || !sourceList.every((item) => typeof item === "string")) return { ok: false, error: "source_message_ids is not a list of strings" };
  const sourcesAll = [...new Set(sourceList as string[])];
  const sources = sourcesAll.filter((id) => allowed.messageIds.includes(id));
  if (sources.length < sourcesAll.length) repairs.push(`dropped ${sourcesAll.length - sources.length} source id(s) the turn doesn't have`);
  let used: string[] = [];
  const usedList = record.used_memory_ids;
  if (Array.isArray(usedList) && usedList.every((item) => typeof item === "string")) {
    const usedAll = [...new Set(usedList as string[])];
    used = usedAll.filter((id) => allowed.memoryIds.includes(id));
    if (used.length < usedAll.length) repairs.push(`dropped ${usedAll.length - used.length} used memory id(s) the turn doesn't have`);
  } else {
    repairs.push(usedList === undefined ? "used_memory_ids was missing; [] used" : "used_memory_ids was not a list of strings; [] used");
  }
  let helped = record.helped;
  if (helped !== null && typeof helped !== "boolean") {
    repairs.push(helped === undefined ? "helped was missing; null used" : "helped was not true, false or null; null used");
    helped = null;
  }
  if (keep !== "none" && sources.length === 0) return { ok: false, error: "a kept memory names no source message the turn has" };
  // What is kept must come from the owner's own message, not from the reply alone: a reply can repeat
  // what someone else wrote (a tool's result, this turn's or an earlier one's, or a recalled passage).
  // Every kind, lessons included (#317 review round 3).
  if (allowed.ownerMessageId !== undefined && keep !== "none" && !sources.includes(allowed.ownerMessageId)) {
    return { ok: false, error: `a kept ${keep} doesn't name the owner's message as its source` };
  }
  return { ok: true, decision: { keep: keep as MemoryDecision["keep"], importance: importance as number, source_message_ids: sources, used_memory_ids: used, helped: helped as boolean | null }, repairs };
}

const KIND_GUIDANCE: Record<LearnedMemoryKind, string> = {
  fact: "a lasting fact about the owner, their work, people or world",
  preference: "how the owner likes things done",
  decision: "a choice the owner made that later work should follow",
  correction: "a correction the owner made, and what is right instead (a lesson for the assistant)",
  lesson: "what the assistant should do differently next time (a lesson for the assistant)",
  open_thread: "something left unfinished to follow up, and what is still open",
};

/** The most characters a learned memory's text keeps. */
export const LEARNED_MEMORY_MAX_CHARS = 600;

export function memoryWriterSystemPrompt(kind: LearnedMemoryKind): string {
  return [
    "You write one short note for an assistant's long-term memory, from the owner's own message in one chat turn.",
    `The note records ${KIND_GUIDANCE[kind]}.`,
    LEARNED_LESSON_KINDS.includes(kind)
      ? 'Write it in the first person as the assistant ("I should ...").'
      : 'Write it in neutral third person about "the owner".',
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

/** The most characters a learned memory's frontmatter keeps of an id list (turn_ids, source_message_ids). */
export const LEARNED_ID_LIST_MAX_CHARS = 8000;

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
  /**
   * What wrote it, when not the per-turn decision: `session_review` for a lesson from the session-end
   * review (#317 phase 2, PR 3). Written as the frontmatter's `source`; absent for a per-turn memory.
   */
  source?: "session_review";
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
    // Id lists are kept whole (a long list cut at 300 characters lost ids the session review relies on).
    `turn_ids: ${frontmatterValue(input.turnIds.join(", "), LEARNED_ID_LIST_MAX_CHARS)}`,
    `source_message_ids: ${frontmatterValue(decision.source_message_ids.join(", "), LEARNED_ID_LIST_MAX_CHARS)}`,
    `why: ${frontmatterValue(JSON.stringify(why), 2000)}`,
    `decision_model: ${frontmatterValue(input.decisionModel, 200)}`,
    `writer_model: ${frontmatterValue(input.writerModel, 200)}`,
    ...(input.source === "session_review" ? ["source: session_review"] : []),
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

/** The most learned files `learnedMemoriesOfConversation` reads, newest first (in memory and undone, each). */
export const LEARNED_CONVERSATION_SCAN_MAX = 2000;

/** The ids of the learned files under one root (`learned/` or `learned/.undone/`), newest first. */
function learnedIdsUnder(root: string): string[] {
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
  return ids.sort((a, b) => (a < b ? 1 : a > b ? -1 : 0));
}

/**
 * The learned memories that came from one conversation (frontmatter `session_key`), newest first, with their
 * full text as written and the owner messages each came from (`source_message_ids`): for the session-end
 * review's dedupe (a lesson whose sources are all already sources of one of these is not written again) and
 * the ids it shows the decision model (#317 phase 2, PR 3). With `includeUndone`, memories the owner undid
 * (under `learned/.undone/`) are included too, marked `undone: true`, so an undo sticks: their sources count
 * as already learned. Reads at most LEARNED_CONVERSATION_SCAN_MAX of the newest files in each place.
 */
export function learnedMemoriesOfConversation(options: { config: MindStoneConfig | undefined; paths?: MindStoneRuntimePaths; sessionKey: string; includeUndone?: boolean }): Array<{ id: string; text: string; sourceMessageIds: string[]; undone: boolean }> {
  const root = learnedMemoryRoot(options.config, options.paths ?? runtimePathsFromEnv());
  const out: Array<{ id: string; text: string; sourceMessageIds: string[]; undone: boolean }> = [];
  const places: Array<{ dir: string; undone: boolean }> = [{ dir: root, undone: false }, ...(options.includeUndone ? [{ dir: join(root, ".undone"), undone: true }] : [])];
  for (const place of places) {
    for (const id of learnedIdsUnder(place.dir).slice(0, LEARNED_CONVERSATION_SCAN_MAX)) {
      try {
        const file = join(place.dir, relativeFileFor(id));
        if (!lstatSync(file).isFile()) continue;
        const parsed = parseMarkdown(readFileSync(file, "utf-8"));
        if (parsed.frontmatter.learned !== "true" || parsed.frontmatter.session_key !== frontmatterValue(options.sessionKey)) continue;
        const sourceMessageIds = (parsed.frontmatter.source_message_ids ?? "").split(",").map((part) => part.trim()).filter(Boolean);
        out.push({ id, text: parsed.body.trim(), sourceMessageIds, undone: place.undone });
      } catch {
        // An unreadable file is skipped: the dedupe is best-effort, the write is not.
      }
    }
  }
  return out;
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
