/**
 * The agent saves what it is told (#342 PR B, #317 PR B): the parts of `memory_save` and `working_note_add`
 * that need no gateway. No model is called here.
 *
 * - What can be saved: only a whole clause of the owner's own typed words, in the current message or, with
 *   `from: "earlier"`, in one of the owner's earlier messages of this conversation that the gateway recorded as typed
 *   on a trusted turn and that no edit or regenerate has taken back (the owner-message ledger below; quotableOwnerText,
 *   then checkOwnerQuote or findOwnerQuote). Text the Console adds to the message is not the owner's: an
 *   attached file's extracted text (its "Attached document(s):" block) and quoted excerpts (Markdown blockquote
 *   lines) are taken out first, and a message whose file block can't be taken out with certainty can't be
 *   quoted at all. The saved text IS the quote: the model never writes the memory's words, so text that reached
 *   the model from anywhere else (a tool result, a file, a web page, an email, an earlier reply, another person)
 *   can't be saved unless the owner typed it in one of those messages.
 * - A quote must be a whole sentence or clause (it starts and ends at a sentence boundary); a whole sentence can
 *   still mislead out of context. It holds no invisible or direction characters.
 * - A quote that looks like a secret (a token shape, a card, SSN or IBAN, a labelled password, PIN or secret) is
 *   refused whole, never partly masked.
 * - Where it goes: a lasting fact, preference, correction or standing rule is a learned memory
 *   (writeLearnedMemory, `source: agent_save`), listed under "What I learned" with undo. A rule for this
 *   conversation only is a `rule` item in the conversation's working note, citing the owner's message.
 * - Provenance is set by code: the source is the matched owner message's id and time, never anything the model sends.
 * - Dedupe by exact text, against learned memories still in memory and the note's live items.
 */
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { PROPOSAL_UNSAFE_TEXT } from "../channels/approval.js";
import { detectClassified } from "../classification/detectors.js";
import type { MindStoneConfig } from "../config/index.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { agentDataDir } from "../paths/agent.js";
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

/**
 * The most calls of each tool one turn may make, whatever their outcome; a call past it is refused, naming its quote
 * (#407: 3 lost the rest of a five-fact message). Each tool counts its own calls: a message with ten facts and a rule
 * for this chat keeps both.
 */
export const AGENT_SAVE_MAX_PER_TURN = 10;
/**
 * A quote's least length in words (#407: "Call me Ana." is three; a 12-character minimum refused it). One word ("yes",
 * "ok") or an emoji alone states nothing. See quoteWordCount.
 */
export const AGENT_SAVE_QUOTE_MIN_WORDS = 2;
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

/** The Console's stand-in for a turn with attachments and no typed text (files/context.ts ATTACHMENT_ONLY_TEXT). */
export const CONSOLE_ATTACHMENT_ONLY_TEXT = "Please refer to the attached file(s).";

/**
 * The part of an owner's message that is their own typed words: the message with every blockquote line, the
 * Console's file-context block and the stand-in notes taken out. Taking text out only ever makes less quotable, so
 * a blockquote the owner typed themselves goes too.
 * - Blockquote lines first, on the raw split at "\n" (only "\r\n" read as a line break): the Console prefixes
 *   every line of a quoted excerpt it splits at "\n", so a lone "\r" inside one is part of that line.
 * - The file block: `file_context_unparsed` when the message has its start but not exactly one block with exactly
 *   one closing fence after it (a file whose text holds a fence, a typed code block after it, two blocks): which
 *   part is the owner's can't be told with certainty, so nothing in it is quotable.
 * - `standIns`: text the gateway or the Console puts in place of an attachment (an image note, which may hold a
 *   vision model's description; a file not read), each a string or a pattern, replaced by a line break.
 */
export function quotableOwnerText(message: string, options: { standIns?: ReadonlyArray<string | RegExp> } = {}): { ok: true; text: string; fileContext: boolean } | { ok: false; reason: "file_context_unparsed" } {
  let text = message.replace(/\r\n/g, "\n").split("\n").filter((line) => !/^\s*>/.test(line)).join("\n");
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
  for (const standIn of [CONSOLE_ATTACHMENT_ONLY_TEXT, ...(options.standIns ?? [])]) {
    text = typeof standIn === "string" ? text.split(standIn).join("\n") : text.replace(new RegExp(standIn.source, standIn.flags.includes("g") ? standIn.flags : `${standIn.flags}g`), "\n");
  }
  return { ok: true, text, fileContext };
}

/** Zero-width characters an editor or a paste can leave in the owner's text: taken out before matching, so they never cause a refusal. */
const ZERO_WIDTH = /[\u200b\u200c\u200d\u2060\ufeff]/g;
/** Variation selectors (U+FE0F after an emoji, and the rest): taken out of the owner's text and the quote alike, so an emoji clause can be saved. */
const VARIATION_SELECTORS = /[\ufe00-\ufe0f\u{e0100}-\u{e01ef}]/gu;

/** Text as quotes are compared: NFC, zero-width characters and variation selectors out, every run of whitespace one space, trimmed. */
export function normalizeQuoteText(text: string): string {
  return text.normalize("NFC").replace(ZERO_WIDTH, "").replace(VARIATION_SELECTORS, "").replace(/\s+/g, " ").trim();
}

/** The owner's text normalised as quotes are, with the positions of the spaces that stand for a line break. */
function normalizeOwnerText(text: string): { text: string; breaks: Set<number> } {
  const source = text.normalize("NFC").replace(ZERO_WIDTH, "").replace(VARIATION_SELECTORS, "").trim();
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
/**
 * What ends a sentence or clause: . ! ? or ; followed by whitespace or the message end, and for a dot, a next word
 * that doesn't start lowercase (so "e.g.", "i.e." and "vs." don't split a sentence; "Dr. Smith" still does). Not a
 * colon (a quote keeps its label: "Don't: share my calendar" never yields "share my calendar"), and not a dot inside
 * a word or number ("prod.example.com", "$1.500").
 */
const CLAUSE_END = /[.!?;]/;
const OPENERS = /["'\u201c\u2018\u00ab(\[]/;
const CLOSERS = /["'\u201d\u2019\u00bb)\]]/;

/** A lowercase letter: after a dot and a space it means the dot was an abbreviation's. */
const LOWERCASE = /\p{Ll}/u;

/** Whether position `k` is the end of the text or a space (normalised whitespace). */
function spaceOrEnd(text: string, k: number): boolean {
  return k >= text.length || text[k] === " ";
}

/** Whether the punctuation at `k` ends a clause: . ! ? or ;, then (after any closing marks) a space or the end. */
function endsAt(text: string, k: number): boolean {
  if (!CLAUSE_END.test(text[k] ?? "")) return false;
  let j = k + 1;
  while (j < text.length && CLOSERS.test(text[j]!)) j += 1;
  if (!spaceOrEnd(text, j)) return false;
  // A dot before a lowercase word is an abbreviation ("e.g. skip the tests", "i.e.", "vs."), not a sentence end.
  return text[k] !== "." || !LOWERCASE.test(text[j + 1] ?? "");
}

function startsClause(text: string, breaks: Set<number>, at: number): boolean {
  let i = at;
  while (i > 0 && OPENERS.test(text[i - 1]!)) i -= 1;
  if (i === 0) return true;
  if (text[i - 1] !== " ") return false;
  if (breaks.has(i - 1)) return true;
  // The clause end just before the space: walk back over closing marks to the punctuation.
  let k = i - 2;
  while (k >= 0 && CLOSERS.test(text[k]!)) k -= 1;
  return k >= 0 && endsAt(text, k);
}

function endsClause(text: string, breaks: Set<number>, end: number): boolean {
  // The quote's own last character ends the clause only when a space or the end follows it.
  if (endsAt(text, end - 1)) return true;
  let j = end;
  while (j < text.length && CLOSERS.test(text[j]!)) j += 1;
  if (j === text.length) return true;
  if (endsAt(text, j)) return true;
  return text[j] === " " && breaks.has(j);
}

/** Whether a normalised quote occurs in the normalised owner text as a whole clause: starting and ending at a boundary. */
function quoteIsClause(owner: { text: string; breaks: Set<number> }, quote: string): "clause" | "fragment" | "absent" {
  let found = false;
  for (let at = owner.text.indexOf(quote); at >= 0; at = owner.text.indexOf(quote, at + 1)) {
    found = true;
    if (startsClause(owner.text, owner.breaks, at) && endsClause(owner.text, owner.breaks, at + quote.length)) return "clause";
  }
  return found ? "fragment" : "absent";
}

/** A letter or digit in any script. */
const WORD_CHAR = /[\p{L}\p{N}]/u;
/** Scripts written without spaces between words: a run of them is split into words with Intl.Segmenter. */
const NO_SPACE_SCRIPT = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}]/u;
let wordSegmenter: Intl.Segmenter | null | undefined;
function segmenter(): Intl.Segmenter | null {
  if (wordSegmenter === undefined) {
    try {
      wordSegmenter = new Intl.Segmenter(undefined, { granularity: "word" });
    } catch {
      wordSegmenter = null;
    }
  }
  return wordSegmenter;
}

/**
 * How many words a quote has: each whitespace-separated token holding a letter or digit (any script, so "Llámame
 * Ana." is two) is one word, and a token in a script written without spaces (Chinese, Japanese, Thai...) counts the
 * words Intl.Segmenter finds in it (without a segmenter, each of its letters). An emoji or punctuation alone is none;
 * "Kestrel-339" is one.
 */
export function quoteWordCount(text: string): number {
  let count = 0;
  for (const token of text.split(/\s+/)) {
    if (!WORD_CHAR.test(token)) continue;
    if (!NO_SPACE_SCRIPT.test(token)) {
      count += 1;
      continue;
    }
    const seg = segmenter();
    const words = seg ? [...seg.segment(token)].filter((part) => part.isWordLike).length : [...token].filter((char) => WORD_CHAR.test(char)).length;
    count += Math.max(1, words);
  }
  return count;
}

/**
 * Whether `quote` is a whole clause of the owner's quotable text (quotableOwnerText): after whitespace is
 * normalised, a verbatim span that starts at the message start, a line break, or after . ! ? or ; and a space (an
 * opening quote mark or bracket allowed between), and ends at a line break, the message end, or . ! ? or ; that a
 * space or the end follows (a closing mark allowed between). A colon is not a boundary. Case and
 * punctuation must match; one pair of quote marks around the whole quote is dropped. At least
 * AGENT_SAVE_QUOTE_MIN_WORDS words (quoteWordCount) and at most `maxChars`; no invisible, control, direction or tag
 * characters. The span returned is the owner's own text.
 */
export function checkOwnerQuote(quote: unknown, ownerText: string, maxChars: number): { ok: true; quote: string } | { ok: false; reason: AgentQuoteRefusal } {
  const found = findOwnerQuote(quote, [ownerText], maxChars);
  return found.ok ? { ok: true, quote: found.quote } : found;
}

/**
 * checkOwnerQuote over several of the owner's messages (`ownerTexts`, newest first, each already quotableOwnerText):
 * the quote must be a whole clause of ONE of them, never a span across two. `index` is the newest message it is a
 * whole clause of; `matches` how many it is a whole clause of. When it is in none as a clause but part of a sentence
 * in one, the refusal is `quote_not_a_clause`.
 */
export function findOwnerQuote(quote: unknown, ownerTexts: readonly string[], maxChars: number): { ok: true; quote: string; index: number; matches: number } | { ok: false; reason: AgentQuoteRefusal } {
  if (typeof quote !== "string" || !quote.trim()) return { ok: false, reason: "quote_missing" };
  // Checked on the quote as sent (zero-width characters included): they can hide text from whoever reads the memory.
  // Variation selectors are the one exception, taken out on both sides (an emoji's U+FE0F).
  const sent = quote.replace(VARIATION_SELECTORS, "").replace(/[\n\t\r]/g, " ");
  if (PERSONA_TEXT_INVISIBLE.test(sent) || PROPOSAL_UNSAFE_TEXT.test(sent)) return { ok: false, reason: "quote_invisible" };
  let wanted = normalizeQuoteText(quote);
  const outer = OUTER_QUOTES.exec(wanted);
  if (outer) wanted = normalizeQuoteText(outer[2]!);
  if (quoteWordCount(wanted) < AGENT_SAVE_QUOTE_MIN_WORDS) return { ok: false, reason: "quote_too_short" };
  if (wanted.length > maxChars) return { ok: false, reason: "quote_too_long" };
  let index = -1;
  let matches = 0;
  let fragment = false;
  ownerTexts.forEach((ownerText, at) => {
    const found = quoteIsClause(normalizeOwnerText(ownerText), wanted);
    if (found === "clause") {
      matches += 1;
      if (index < 0) index = at;
    } else if (found === "fragment") {
      fragment = true;
    }
  });
  if (index >= 0) return { ok: true, quote: wanted, index, matches };
  return { ok: false, reason: fragment ? "quote_not_a_clause" : "quote_not_in_message" };
}

// --- The owner-message ledger (#407): which earlier messages of a conversation can be quoted with `from: "earlier"`.

/** The most owner messages one conversation's ledger keeps (the newest); an older one can no longer be quoted. */
export const AGENT_SAVE_LEDGER_MAX = 500;

/**
 * `<dataDir>/agent-saves/<sha256 of the session key>.json` (0600): the transcript ids of the owner's messages from
 * turns that were offered the save tools (the gateway's agentSaveTurnTrusted: the owner's own Console turn, not an
 * edit or a regenerate), newest last. Written only by the gateway, never from a request. An id leaves it when any
 * later turn asks to take that message back (an edit or a regenerate); a request that can't name the messages it
 * takes back empties it.
 */
export function agentSaveLedgerFile(sessionKey: string, paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  // Per agent store (#391): `<dataDir>/agent-saves` for the default store, the User agent's own folder for one.
  return join(agentDataDir(paths), "agent-saves", `${createHash("sha256").update(sessionKey).digest("hex")}.json`);
}

type LedgerEntry = { id: string; at: string };

function isLedgerEntry(value: unknown): value is LedgerEntry {
  const entry = value as LedgerEntry | null;
  return typeof entry === "object" && entry !== null && typeof entry.id === "string" && entry.id.length > 0 && entry.id.length <= 200 && typeof entry.at === "string";
}

/** The ledger's owner message ids; empty when there is none or it can't be read (then nothing earlier can be quoted). */
export function readAgentSaveLedger(sessionKey: string, paths?: MindStoneRuntimePaths): Set<string> {
  return new Set(readLedgerEntries(sessionKey, paths).map((entry) => entry.id));
}

function readLedgerEntries(sessionKey: string, paths?: MindStoneRuntimePaths): LedgerEntry[] {
  const file = agentSaveLedgerFile(sessionKey, paths);
  if (!existsSync(file)) return [];
  try {
    const parsed = JSON.parse(readFileSync(file, "utf-8")) as { version?: unknown; sessionKey?: unknown; messages?: unknown };
    if (parsed.version !== 1 || parsed.sessionKey !== sessionKey || !Array.isArray(parsed.messages) || !parsed.messages.every(isLedgerEntry)) return [];
    return parsed.messages;
  } catch {
    return [];
  }
}

function writeLedgerEntries(sessionKey: string, messages: readonly LedgerEntry[], paths?: MindStoneRuntimePaths): void {
  const file = agentSaveLedgerFile(sessionKey, paths);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.tmp`;
  try {
    writeFileSync(temp, `${JSON.stringify({ version: 1, sessionKey, messages: messages.slice(-AGENT_SAVE_LEDGER_MAX) })}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, file);
  } catch (error) {
    try { unlinkSync(temp); } catch { /* nothing to remove */ }
    throw error;
  }
}

/** Adds an owner message to the ledger (synchronously read, changed and written, so nothing in this process interleaves). */
export function recordAgentSaveOwnerMessage(input: { sessionKey: string; entryId: string; paths?: MindStoneRuntimePaths; now?: Date }): void {
  const messages = readLedgerEntries(input.sessionKey, input.paths).filter((entry) => entry.id !== input.entryId);
  writeLedgerEntries(input.sessionKey, [...messages, { id: input.entryId, at: (input.now ?? new Date()).toISOString() }], input.paths);
}

/**
 * Takes messages out of the ledger: the ids given, or every one (`"all"`). Fails closed: when the ledger can't be
 * rewritten, its file is removed; only when that fails too does this throw.
 */
export function forgetAgentSaveOwnerMessages(input: { sessionKey: string; ids: readonly string[] | "all"; paths?: MindStoneRuntimePaths }): void {
  const file = agentSaveLedgerFile(input.sessionKey, input.paths);
  if (!existsSync(file)) return;
  try {
    if (input.ids === "all") {
      unlinkSync(file);
      return;
    }
    const gone = new Set(input.ids);
    const messages = readLedgerEntries(input.sessionKey, input.paths);
    if (!messages.some((entry) => gone.has(entry.id))) return;
    writeLedgerEntries(input.sessionKey, messages.filter((entry) => !gone.has(entry.id)), input.paths);
  } catch (error) {
    if (existsSync(file)) unlinkSync(file);
    if (input.ids === "all") throw error;
  }
}

// --- Secrets.

/**
 * A labelled secret: a word that names one, up to four words more ("password for the router"), then "is", "was",
 * ":", "=", "-" or "->" and a value. Best-effort: a word list, so other phrasings get through, and a label word used
 * plainly ("The password is changed every 90 days.") is refused too. Linear: every part is bounded, or a run with
 * nothing after it to fail on.
 */
const SECRET_LABEL = "(?:password|passwd|passcode|passphrase|pass code|pass|pwd|pw|pin(?: code| number)?|code|secret(?: key| access key)?|security answer|security code|ssn|ss#|social security(?: number)?|cvv|cvc|api key|access key|private key|recovery code|backup code|wi-?fi key)";
const LABELLED_SECRET = new RegExp(`(?<![A-Za-z])${SECRET_LABEL}(?![A-Za-z])(?:\\s{1,3}[^\\s:=]{1,24}){0,4}(?:\\s{1,3}(?:is|was)(?![A-Za-z])|\\s{0,3}[=:]|\\s{1,3}(?:->|-))\\s{0,3}["'\`]?[^\\s"'\`]{3,}`, "i");
/**
 * A secret said without a separator: a PIN, passcode, password, pass, pwd, pw, code, SSN or CVV label (optionally
 * "number" or "code" after it), then four digits typed in groups ("My SSN 123 45 6789.", "PIN 48 21.", main's form)
 * or a value of at least four characters holding a digit ("my PIN 4821", "pw hunter2.", "Code 7731."); or "alarm" (optionally "code") then at least four digits that aren't a time ("Alarm
 * 9911.", not "Alarm 0700am"). Short quotes pass the 2-word minimum since #407, so the old 12-character floor no
 * longer refuses these. A label then a word with no digit ("code review", "pass the salt") is not one.
 */
const LABELLED_NUMBER = /(?<![A-Za-z])(?:(?:pin|passcode|password|pass|pwd|pw|code|ssn|cvv)\s{1,3}(?:number\s{1,3}|code\s{1,3})?(?:[0-9](?:[ -]?[0-9]){3}|(?=[^\s0-9]*[0-9])\S{4,})|alarm\s{1,3}(?:code\s{1,3})?[0-9](?:[ -]?[0-9]){3,}(?![0-9]|\s?[ap]\.?m))/i;
/** ddd-dd-dddd anywhere, as an SSN (the classification detector leaves out ranges never issued; a memory need not). */
const BARE_SSN = /(?<![0-9])[0-9]{3}-[0-9]{2}-[0-9]{4}(?![0-9])/;
/** An AWS-style secret key (40 characters of base64 with upper, lower and digits): it has no prefix of its own. */
const BARE_SECRET_KEY = /(?<![A-Za-z0-9/+=])(?=[A-Za-z0-9/+]{0,39}[0-9])(?=[A-Za-z0-9/+]{0,39}[a-z])(?=[A-Za-z0-9/+]{0,39}[A-Z])[A-Za-z0-9/+]{40}(?![A-Za-z0-9/+=])/;

/**
 * Whether a short quote (at most 3 words) has the shape of a code rather than a fact (#408 security review): a run of
 * 4 or more digits (spaces or hyphens between them allowed), or a token of 6 or more characters mixing letters and
 * digits. "Gate 4417.", "Safe 0042." and "OTP 482193." are codes; "Call me Ana.", "I am 34." and "Call me R2D2." are
 * not. A short quote with a year ("Born in 1985.") is refused too, which costs little. A shape check, not a list of
 * words, so a label nobody thought of is caught as well.
 */
export function shortQuoteLooksLikeCode(text: string): boolean {
  if (quoteWordCount(text) > 3) return false;
  return /(?<![0-9])[0-9](?:[ -]?[0-9]){3,}/.test(text) || text.split(/\s+/).some((token) => token.length >= 6 && /\p{L}/u.test(token) && /[0-9]/.test(token));
}

/**
 * Why a quote looks like a secret, or undefined: a token shape (redactSecrets' patterns, as the classification
 * `credential` detector), a payment card, SSN or IBAN (#324's detectors), a labelled password, PIN, passphrase,
 * secret or SSN, a bare AWS-style secret key, or a short quote shaped like a code (shortQuoteLooksLikeCode). Shapes
 * and labels only: a secret with neither (a passphrase typed alone) is not caught.
 */
export function agentQuoteSecret(text: string): string | undefined {
  const hit = detectClassified(text)[0];
  if (hit) return hit.category;
  if (LABELLED_SECRET.test(text) || LABELLED_NUMBER.test(text)) return "labelled_secret";
  if (BARE_SSN.test(text)) return "us_ssn";
  if (BARE_SECRET_KEY.test(text)) return "secret_key";
  if (shortQuoteLooksLikeCode(text)) return "short_code";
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
  /** When the owner sent that message (its transcript timestamp). */
  ownerMessageAt?: string;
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
    ...(input.ownerMessageAt ? { sourceMessageAt: input.ownerMessageAt } : {}),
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
