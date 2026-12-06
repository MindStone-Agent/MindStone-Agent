/**
 * The agent saves what it is told (#342 PR B, #317 PR B): the parts of `memory_save` and `working_note_add`
 * that need no gateway. No model is called here.
 *
 * - What can be saved: only a whole clause of the owner's own typed words in the current message
 *   (quotableOwnerText, then checkOwnerQuote). Text the Console adds to the message is not the owner's: an
 *   attached file's extracted text (its "Attached document(s):" block) and quoted excerpts (Markdown blockquote
 *   lines) are taken out first, and a message whose file block can't be taken out with certainty can't be
 *   quoted at all. The saved text IS the quote: the model never writes the memory's words, so text that reached
 *   the model from anywhere else (a tool result, a file, a web page, an email, an earlier reply, another person)
 *   can't be saved unless the owner typed it in this message.
 * - A quote starts and ends at a clause boundary, so a fragment can't reverse what the owner said ("It is
 *   unsafe to deploy" never yields "safe to deploy"); it holds no invisible or direction characters.
 * - A quote that looks like a secret (a token shape, a card, SSN or IBAN, a labelled password, PIN or secret) is
 *   refused whole, never partly masked.
 * - Where it goes: a lasting fact, preference, correction or standing rule is a learned memory
 *   (writeLearnedMemory, `source: agent_save`), listed under "What I learned" with undo. A rule for this
 *   conversation only is a `rule` item in the conversation's working note, citing the owner's message.
 * - Provenance is set by code: the source is the current owner message's id, never anything the model sends.
 * - Dedupe by exact text, against learned memories still in memory and the note's live items.
 */
import { PROPOSAL_UNSAFE_TEXT } from "../channels/approval.js";
import { detectClassified } from "../classification/detectors.js";
import type { MindStoneConfig } from "../config/index.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { PERSONA_TEXT_INVISIBLE } from "../persona/create.js";
import { cleanLearnedMemoryText, findLearnedMemoryByText, writeLearnedMemory, type LearnedMemoryKind } from "./learning.js";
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
/** A quote's least length in visible characters (whitespace not counted): a word or two ("yes", "do that") states nothing. */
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

export type AgentQuoteRefusal =
  | "quote_missing"
  | "quote_too_short"
  | "quote_too_long"
  | "quote_invisible"
  | "quote_not_in_message"
  | "quote_not_a_clause"
  | "quote_secret"
  | "file_context_unparsed";

// --- The owner's own words in a message.

/**
 * How the Console adds an attached file's extracted text to the user's message (Console repo:
 * packages/api/src/files/context.ts extractFileContext, prepended by agents/client.ts prependContextText):
 * this line, the files' text (each `# "name"` and its text, `---` between files), then a line of three
 * backticks, then the typed message. Quoted excerpts ("Add to chat", utils/quotes.ts) are Markdown blockquote
 * lines (`> ...`) put before that.
 */
export const CONSOLE_FILE_CONTEXT_START = "Attached document(s):\n```md";
const FENCE_CLOSE = "\n```";

/**
 * The part of an owner's message that is their own typed words: the message with the Console's file-context
 * block and every blockquote line taken out. Taking text out only ever makes less quotable, so a blockquote the
 * owner typed themselves goes too. `file_context_unparsed`: the message has the file-context start but not
 * exactly one block with exactly one closing fence after it (a file whose text holds a fence, a typed code block
 * after it, two blocks): which part is the owner's can't be told with certainty, so nothing in it is quotable.
 */
export function quotableOwnerText(message: string): { ok: true; text: string; fileContext: boolean } | { ok: false; reason: "file_context_unparsed" } {
  let text = message.replace(/\r\n?/g, "\n");
  const start = text.indexOf(CONSOLE_FILE_CONTEXT_START);
  let fileContext = false;
  if (start >= 0) {
    if (text.indexOf(CONSOLE_FILE_CONTEXT_START, start + 1) >= 0) return { ok: false, reason: "file_context_unparsed" };
    const body = start + CONSOLE_FILE_CONTEXT_START.length;
    const close = text.indexOf(FENCE_CLOSE, body);
    if (close < 0 || text.indexOf(FENCE_CLOSE, close + 1) >= 0) return { ok: false, reason: "file_context_unparsed" };
    text = `${text.slice(0, start)}\n${text.slice(close + FENCE_CLOSE.length)}`;
    fileContext = true;
  }
  text = text.split("\n").filter((line) => !/^\s*>/.test(line)).join("\n");
  return { ok: true, text, fileContext };
}

/** Zero-width characters an editor or a paste can leave in the owner's text: taken out before matching, so they never cause a refusal. */
const ZERO_WIDTH = /[​‌‍⁠﻿]/g;

/** Text as quotes are compared: NFC, zero-width characters out, every run of whitespace one space, trimmed. */
export function normalizeQuoteText(text: string): string {
  return text.normalize("NFC").replace(ZERO_WIDTH, "").replace(/\s+/g, " ").trim();
}

/** The owner's text normalised as quotes are, with the positions of the spaces that stand for a line break. */
function normalizeOwnerText(text: string): { text: string; breaks: Set<number> } {
  const source = text.normalize("NFC").replace(ZERO_WIDTH, "").trim();
  let out = "";
  const breaks = new Set<number>();
  for (const run of source.split(/(\s+)/)) {
    if (!run) continue;
    if (/^\s+$/.test(run)) {
      if (run.includes("\n")) breaks.add(out.length);
      out += " ";
    } else {
      out += run;
    }
  }
  return { text: out, breaks };
}

/** One pair of quote marks a model may put around its quote (straight, curly or guillemets). */
const OUTER_QUOTES = /^(["'“‘«])([\s\S]*)(["'”’»])$/;
/** What ends a clause: the quote starts after one of these (or a line break, or the message start) and ends at one. */
const CLAUSE_END = /[.!?;:]/;
const OPENERS = /["'“‘«(\[]/;
const CLOSERS = /["'”’»)\]]/;

function startsClause(text: string, breaks: Set<number>, at: number): boolean {
  let i = at;
  while (i > 0 && OPENERS.test(text[i - 1]!)) i -= 1;
  if (i === 0) return true;
  const before = text[i - 1]!;
  if (CLAUSE_END.test(before)) return true;
  if (before !== " ") return false;
  return breaks.has(i - 1) || i - 1 === 0 || CLAUSE_END.test(text[i - 2]!);
}

function endsClause(text: string, breaks: Set<number>, quote: string, end: number): boolean {
  if (CLAUSE_END.test(quote.at(-1)!)) return true;
  let j = end;
  while (j < text.length && CLOSERS.test(text[j]!)) j += 1;
  if (j === text.length) return true;
  if (CLAUSE_END.test(text[j]!)) return true;
  return text[j] === " " && breaks.has(j);
}

/** Whether a normalised quote occurs in the normalised owner text as a whole clause: starting and ending at a boundary. */
function quoteIsClause(owner: { text: string; breaks: Set<number> }, quote: string): "clause" | "fragment" | "absent" {
  let found = false;
  for (let at = owner.text.indexOf(quote); at >= 0; at = owner.text.indexOf(quote, at + 1)) {
    found = true;
    if (startsClause(owner.text, owner.breaks, at) && endsClause(owner.text, owner.breaks, quote, at + quote.length)) return "clause";
  }
  return found ? "fragment" : "absent";
}

function visibleLength(text: string): number {
  return [...text].filter((char) => !/\s/.test(char)).length;
}

/**
 * Whether `quote` is a whole clause of the owner's quotable text (quotableOwnerText): after whitespace is
 * normalised, a verbatim span that starts at the message start or after . ! ? ; : or a line break (an opening
 * quote mark or bracket allowed between) and ends at one of those, a closing mark, or the message end. Case and
 * punctuation must match; one pair of quote marks around the whole quote is dropped. At least
 * AGENT_SAVE_QUOTE_MIN_CHARS visible characters and at most `maxChars`; no invisible, control, direction or tag
 * characters. The span returned is the owner's own text.
 */
export function checkOwnerQuote(quote: unknown, ownerText: string, maxChars: number): { ok: true; quote: string } | { ok: false; reason: AgentQuoteRefusal } {
  if (typeof quote !== "string" || !quote.trim()) return { ok: false, reason: "quote_missing" };
  // Checked on the quote as sent (zero-width characters included): they can hide text from whoever reads the memory.
  if (PERSONA_TEXT_INVISIBLE.test(quote.replace(/[\n\t\r]/g, " ")) || PROPOSAL_UNSAFE_TEXT.test(quote.replace(/[\n\t\r]/g, " "))) return { ok: false, reason: "quote_invisible" };
  let wanted = normalizeQuoteText(quote);
  const outer = OUTER_QUOTES.exec(wanted);
  if (outer) wanted = normalizeQuoteText(outer[2]!);
  if (visibleLength(wanted) < AGENT_SAVE_QUOTE_MIN_CHARS) return { ok: false, reason: "quote_too_short" };
  if (wanted.length > maxChars) return { ok: false, reason: "quote_too_long" };
  const found = quoteIsClause(normalizeOwnerText(ownerText), wanted);
  if (found === "absent") return { ok: false, reason: "quote_not_in_message" };
  if (found === "fragment") return { ok: false, reason: "quote_not_a_clause" };
  return { ok: true, quote: wanted };
}

// --- Secrets.

/**
 * A labelled secret: a word that names one, then (after "is", ":", "=" or "-") a value. Linear: each part is a
 * bounded run that can start only where the character before is not part of it.
 */
const LABELLED_SECRET = /(?<![A-Za-z])(?:password|passwd|passcode|passphrase|pass code|pin(?: code| number)?|secret(?: key| access key)?|ssn|social security number|security code|cvv|cvc|api key|access key|private key|recovery code|backup code|wi-?fi key)\s{0,3}(?:is|was|=|:|-)\s{0,3}["'`]?[^\s"'`]{3,}/i;
/** A PIN, passcode or SSN said without a separator ("my PIN 4321"): the label then a run of at least four digits. */
const LABELLED_NUMBER = /(?<![A-Za-z])(?:pin|passcode|password|ssn|cvv)\s{1,3}(?:number\s{1,3}|code\s{1,3})?[0-9](?:[ -]?[0-9]){3}/i;
/** An AWS-style secret key (40 characters of base64 with upper, lower and digits): it has no prefix of its own. */
const BARE_SECRET_KEY = /(?<![A-Za-z0-9/+=])(?=[A-Za-z0-9/+]{0,39}[0-9])(?=[A-Za-z0-9/+]{0,39}[a-z])(?=[A-Za-z0-9/+]{0,39}[A-Z])[A-Za-z0-9/+]{40}(?![A-Za-z0-9/+=])/;

/**
 * Why a quote looks like a secret, or undefined: a token shape (redactSecrets' patterns, as the classification
 * `credential` detector), a payment card, SSN or IBAN (#324's detectors), a labelled password, PIN, passphrase,
 * secret or SSN, or a bare AWS-style secret key. Shapes and labels only: a secret with neither (a passphrase
 * typed alone) is not caught.
 */
export function agentQuoteSecret(text: string): string | undefined {
  const hit = detectClassified(text)[0];
  if (hit) return hit.category;
  if (LABELLED_SECRET.test(text) || LABELLED_NUMBER.test(text)) return "labelled_secret";
  if (BARE_SECRET_KEY.test(text)) return "secret_key";
  return undefined;
}

/** A saved memory's text: the owner's words, marked as theirs (recall shows it with this lead-in). */
export function agentSavedMemoryText(quote: string): string {
  return `The owner said, in their own words: "${quote}"`;
}

export type AgentMemorySaveResult =
  | { outcome: "saved"; id: string; file: string; storedKind: LearnedMemoryKind; text: string }
  | { outcome: "duplicate"; id: string; storedKind: string; text: string };

/**
 * Saves a checked quote (checkOwnerQuote, no secret) as a learned memory with `source: agent_save`, citing only
 * the owner's message, or finds the same text already saved (and reports that memory's own kind). Throws when the
 * file can't be written.
 */
export function saveAgentMemory(input: {
  config: MindStoneConfig | undefined;
  paths?: MindStoneRuntimePaths;
  kind: AgentMemorySaveKind;
  /** The quote, already checked. */
  quote: string;
  ownerMessageId: string;
  sessionKey: string;
  conversationId?: string;
  runId?: string;
  agentId?: string;
  now?: Date;
}): AgentMemorySaveResult {
  const storedKind = AGENT_MEMORY_KIND_STORED[input.kind];
  // As the file will hold it (the write cleans it the same way), so the result and the dedupe see the saved text.
  const text = cleanLearnedMemoryText(agentSavedMemoryText(input.quote));
  if (!text) throw new Error("the memory has no text");
  const existing = findLearnedMemoryByText({ config: input.config, paths: input.paths, text });
  if (existing) return { outcome: "duplicate", id: existing.id, storedKind: existing.kind, text };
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
  return { outcome: "saved", id: written.id, file: written.file, storedKind, text };
}

export type AgentNoteRuleResult =
  | { outcome: "added"; itemId: string; line: string; expires: string; expiredItemIds: string[]; agedItemIds: string[] }
  | { outcome: "duplicate"; itemId: string; line: string }
  | { outcome: "not_kept"; line: string };

/**
 * Adds a checked quote (checkOwnerQuote, no secret) to the conversation's working note as a `rule` item citing
 * the owner's message, or finds the same text among its live items. Read, applied and written in one synchronous
 * step: the background maintainer re-reads the note just before it writes (also synchronously), so neither loses
 * the other's change. `not_kept`: the note is full of items more important than this one, so the cap would drop
 * it at once; then nothing is written (no other item ages out or expires for it). `line` is the stored text.
 */
export function addAgentWorkingNoteRule(input: { sessionKey: string; paths?: MindStoneRuntimePaths; quote: string; ownerMessageId: string; now?: Date }): AgentNoteRuleResult {
  // The note's own line cleaning (masking again, one line, at most WORKING_NOTE_ITEM_MAX_CHARS).
  const line = cleanWorkingNoteLine(input.quote);
  if (!line) throw new Error("the rule has no text");
  const now = input.now ?? new Date();
  const state = readWorkingNote(input.sessionKey, input.paths);
  const same = liveWorkingNoteItems(state.items, now).find((item) => item.text === line);
  if (same) return { outcome: "duplicate", itemId: same.id, line };
  const applied = applyWorkingNoteUpdate(state, {
    additions: [{ class: "rule", text: line, source_entry_ids: [input.ownerMessageId], importance: AGENT_SAVE_IMPORTANCE, models: { decision: "none", writer: "none" }, origin: "agent_save" }],
    close: [],
    readEntryIds: [],
    now,
  });
  const added = applied.report.added[0];
  if (!added) return { outcome: "not_kept", line };
  writeWorkingNote(applied.state, input.paths);
  const item = applied.state.items.find((candidate) => candidate.id === added.item_id)!;
  return { outcome: "added", itemId: added.item_id, line, expires: item.expires, expiredItemIds: applied.report.expired, agedItemIds: applied.report.aged };
}
