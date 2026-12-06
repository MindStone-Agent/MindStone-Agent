/**
 * The agent saves what it is told (#342 PR B, #317 PR B): the parts of `memory_save` and `working_note_add`
 * that need no gateway. No model is called here.
 *
 * - What can be saved: only a verbatim span of the owner's current message (checkOwnerQuote). The saved text
 *   IS that span: the model never writes the memory's words, so text that reached the model from anywhere
 *   else (a tool result, a web page, an email, an earlier reply, another person) can't be saved unless the
 *   owner said it in this message.
 * - Where it goes: a lasting fact, preference, correction or standing rule is a learned memory
 *   (writeLearnedMemory, `source: agent_save`), listed under "What I learned" with undo. A rule for this
 *   conversation only is a `rule` item in the conversation's working note, citing the owner's message.
 * - Provenance is set by code: the source is the current owner message's id, never anything the model sends.
 * - Masking as implicit learning masks (redactSecrets); a quote that is nothing but a secret is refused.
 * - Dedupe by exact text, against learned memories still in memory and the note's live items.
 */
import type { MindStoneConfig } from "../config/index.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { cleanLearnedMemoryText, findLearnedMemoryByText, writeLearnedMemory, type LearnedMemoryKind } from "./learning.js";
import { REDACTED_SECRET, redactSecrets } from "./redact.js";
import {
  WORKING_NOTE_ITEM_MAX_CHARS,
  applyWorkingNoteUpdate,
  cleanWorkingNoteLine,
  liveWorkingNoteItems,
  readWorkingNote,
  writeWorkingNote,
} from "./working-note.js";

export const AGENT_MEMORY_SAVE_TOOL_NAME = "memory_save";
export const AGENT_WORKING_NOTE_ADD_TOOL_NAME = "working_note_add";
export const AGENT_SAVE_TOOL_NAMES = [AGENT_MEMORY_SAVE_TOOL_NAME, AGENT_WORKING_NOTE_ADD_TOOL_NAME] as const;

/** The most calls of each tool one turn may make, whatever their outcome; a call past it is refused. */
export const AGENT_SAVE_MAX_PER_TURN = 3;
/** A quote's least length, after whitespace is normalised: a word or two ("yes", "do that") states nothing. */
export const AGENT_SAVE_QUOTE_MIN_CHARS = 12;
/** A memory's quote at most (the memory's text is the quote with a short lead-in, under LEARNED_MEMORY_MAX_CHARS). */
export const AGENT_MEMORY_QUOTE_MAX_CHARS = 500;
/** A working-note rule's quote at most: one note item. */
export const AGENT_NOTE_QUOTE_MAX_CHARS = WORKING_NOTE_ITEM_MAX_CHARS;
/** The importance an owner's own explicit save gets (implicit learning's high band). */
export const AGENT_SAVE_IMPORTANCE = 0.8;

/** What memory_save accepts. A standing rule for every conversation is stored as a preference (how the owner wants things done). */
export const AGENT_MEMORY_SAVE_KINDS = ["fact", "preference", "correction", "rule"] as const;
export type AgentMemorySaveKind = (typeof AGENT_MEMORY_SAVE_KINDS)[number];
export const AGENT_MEMORY_KIND_STORED: Readonly<Record<AgentMemorySaveKind, LearnedMemoryKind>> = {
  fact: "fact",
  preference: "preference",
  correction: "correction",
  rule: "preference",
};

export type AgentQuoteRefusal = "quote_missing" | "quote_too_short" | "quote_too_long" | "quote_not_in_message" | "quote_only_secret";

/** Text as quotes are compared: NFC, every run of whitespace one space, trimmed. */
export function normalizeQuoteText(text: string): string {
  return text.normalize("NFC").replace(/\s+/g, " ").trim();
}

/** One pair of quote marks a model may put around its quote (straight, curly or guillemets). */
const OUTER_QUOTES = /^(["'“‘«])([\s\S]*)(["'”’»])$/;

/**
 * Whether `quote` is a verbatim span of the owner's message (after whitespace normalisation), at least
 * AGENT_SAVE_QUOTE_MIN_CHARS and at most `maxChars`. Case and punctuation must match; one pair of quote
 * marks around the whole quote is not part of it. The span returned is the owner's own text.
 */
export function checkOwnerQuote(quote: unknown, ownerText: string, maxChars: number): { ok: true; quote: string } | { ok: false; reason: AgentQuoteRefusal } {
  if (typeof quote !== "string" || !quote.trim()) return { ok: false, reason: "quote_missing" };
  let wanted = normalizeQuoteText(quote);
  const outer = OUTER_QUOTES.exec(wanted);
  if (outer) wanted = normalizeQuoteText(outer[2]!);
  if (wanted.length < AGENT_SAVE_QUOTE_MIN_CHARS) return { ok: false, reason: "quote_too_short" };
  if (wanted.length > maxChars) return { ok: false, reason: "quote_too_long" };
  if (!normalizeQuoteText(ownerText).includes(wanted)) return { ok: false, reason: "quote_not_in_message" };
  return { ok: true, quote: wanted };
}

/** The quote masked as implicit learning masks it; refused when what is left besides the mask is too short to state anything. */
export function maskAgentQuote(quote: string): { ok: true; text: string; masked: boolean } | { ok: false; reason: "quote_only_secret" } {
  const text = redactSecrets(quote);
  const masked = text !== quote;
  if (masked && normalizeQuoteText(text.split(REDACTED_SECRET).join(" ")).length < AGENT_SAVE_QUOTE_MIN_CHARS) return { ok: false, reason: "quote_only_secret" };
  return { ok: true, text, masked };
}

/** A saved memory's text: the owner's words, marked as theirs (recall shows it with this lead-in). */
export function agentSavedMemoryText(quote: string): string {
  return `The owner said, in their own words: "${quote}"`;
}

export type AgentMemorySaveResult =
  | { outcome: "saved"; id: string; file: string; storedKind: LearnedMemoryKind; masked: boolean; text: string }
  | { outcome: "duplicate"; id: string; storedKind: LearnedMemoryKind; masked: boolean; text: string };

/**
 * Saves a checked quote (checkOwnerQuote, then maskAgentQuote) as a learned memory with `source: agent_save`,
 * citing only the owner's message, or finds the same text already saved. Throws when the file can't be written.
 */
export function saveAgentMemory(input: {
  config: MindStoneConfig | undefined;
  paths?: MindStoneRuntimePaths;
  kind: AgentMemorySaveKind;
  /** The quote, already checked and masked. */
  maskedQuote: string;
  masked: boolean;
  ownerMessageId: string;
  sessionKey: string;
  conversationId?: string;
  runId?: string;
  agentId?: string;
  now?: Date;
}): AgentMemorySaveResult {
  const storedKind = AGENT_MEMORY_KIND_STORED[input.kind];
  // As the file will hold it (the write cleans it the same way), so the result and the dedupe see the saved text.
  const text = cleanLearnedMemoryText(agentSavedMemoryText(input.maskedQuote));
  if (!text) throw new Error("the memory has no text");
  const existing = findLearnedMemoryByText({ config: input.config, paths: input.paths, text });
  if (existing) return { outcome: "duplicate", id: existing, storedKind, masked: input.masked, text };
  const written = writeLearnedMemory({
    config: input.config,
    ...(input.paths ? { paths: input.paths } : {}),
    decision: { keep: storedKind, importance: AGENT_SAVE_IMPORTANCE, source_message_ids: [input.ownerMessageId], used_memory_ids: [], helped: null },
    text,
    sessionKey: input.sessionKey,
    ...(input.conversationId ? { conversationId: input.conversationId } : {}),
    turnIds: [input.ownerMessageId],
    ...(input.runId ? { runId: input.runId } : {}),
    ...(input.agentId ? { agentId: input.agentId } : {}),
    source: "agent_save",
    ...(input.now ? { now: input.now } : {}),
  });
  return { outcome: "saved", id: written.id, file: written.file, storedKind, masked: input.masked, text };
}

export type AgentNoteRuleResult =
  | { outcome: "added"; itemId: string; masked: boolean; expires: string; expiredItemIds: string[]; agedItemIds: string[] }
  | { outcome: "duplicate"; itemId: string; masked: boolean }
  | { outcome: "not_kept"; masked: boolean; agedItemIds: string[] };

/**
 * Adds a checked, masked quote (checkOwnerQuote, then maskAgentQuote) to the conversation's working note as a `rule` item citing the owner's message, or finds
 * the same text among its live items. Read, applied and written in one synchronous step: the background
 * maintainer re-reads the note just before it writes (also synchronously), so neither loses the other's change.
 * `not_kept`: the note was full of items more important than this one, so the cap dropped it at once.
 */
export function addAgentWorkingNoteRule(input: { sessionKey: string; paths?: MindStoneRuntimePaths; maskedQuote: string; masked: boolean; ownerMessageId: string; now?: Date }): AgentNoteRuleResult {
  // The note's own line cleaning (masking again, one line, at most WORKING_NOTE_ITEM_MAX_CHARS).
  const line = cleanWorkingNoteLine(input.maskedQuote);
  if (!line) throw new Error("the rule has no text");
  const masked = input.masked;
  const now = input.now ?? new Date();
  const state = readWorkingNote(input.sessionKey, input.paths);
  const same = liveWorkingNoteItems(state.items, now).find((item) => item.text === line);
  if (same) return { outcome: "duplicate", itemId: same.id, masked };
  const applied = applyWorkingNoteUpdate(state, {
    additions: [{ class: "rule", text: line, source_entry_ids: [input.ownerMessageId], importance: AGENT_SAVE_IMPORTANCE, models: { decision: "none", writer: "none" }, origin: "agent_save" }],
    close: [],
    readEntryIds: [],
    now,
  });
  writeWorkingNote(applied.state, input.paths);
  const added = applied.report.added[0];
  if (!added) return { outcome: "not_kept", masked, agedItemIds: applied.report.aged };
  const item = applied.state.items.find((candidate) => candidate.id === added.item_id)!;
  return { outcome: "added", itemId: added.item_id, masked, expires: item.expires, expiredItemIds: applied.report.expired, agedItemIds: applied.report.aged };
}
