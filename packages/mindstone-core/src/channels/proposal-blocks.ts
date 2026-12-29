import { parse, postprocess, preprocess } from "micromark";
import { hasPersonaProposalShape } from "../persona/create.js";

/**
 * Proposal blocks in a reply (#416), classified by where a CommonMark parser (micromark) puts them, so
 * what is taken out of the reply is decided the way the reply is displayed (PM ruling: what CommonMark
 * displays is the single source of truth).
 *
 * - A fenced code block whose info names a proposal kind (`mindstone-<kind>-proposal`, any case, after
 *   an optional language word) is a block when it sits at the top level or in a list item. Its JSON is
 *   read from its content, or from the info line after the kind; doubled openers at its start are one.
 * - In a blockquote (on a line with its own `>`), in an indented code block or in another fenced block it
 *   is an example: left exactly as written, never proposed.
 * - A block is cut out and leaves a paragraph break (PM ruling, round 6; the paragraph-break seam: `cleanCut`,
 *   `lineInList`, `listGoesOn`): a block that is its lines' whole text goes with its indent and the line break
 *   that ends it, and a bare list marker before it (an item that is only the block); text before or after it
 *   on its line stays; where text comes before it, an empty line separates that text from what follows, or,
 *   where the block is in a list that goes on after it, a hard line break (two spaces) ends the line before,
 *   so a tight list stays tight. "In a list" is read from the lines as CommonMark places them (an item's
 *   line, a continuation or lazy line of an item's paragraph, or an item's content column), the same in every
 *   read. The rest of the reply is read, and shown, as CommonMark reads the reply with each block replaced
 *   that way; scripts/persona-proposal-rule-b.mts checks it against micromark's own list reading.
 *
 * Departures from CommonMark (PM ruling), each allowed for one of two reasons and tested:
 * (a) CommonMark alone would show real proposal JSON raw (a paragraph, quote text or a code box with the
 *     JSON in it, and nothing recorded);
 * (b) our own removal of a block changes how the remaining text pairs: the text left after removal must
 *     render as CommonMark renders the reply with that block cut out and replaced by a paragraph break,
 *     never pulling neighbouring prose into a code box (scripts/persona-proposal-rule-b.mts checks it).
 * - D1 (a), same-line text: `text ```mindstone-persona-proposal {...}` is a paragraph to the parser. A
 *   persona's is a block when its JSON has a persona proposal's shape (name and persona text, PM ruling),
 *   with or without words after it, which stay text; without the shape it is text, no note.
 * - D2 (a), an opener at the end of a text line with the JSON on the next lines (the shape decides, as D1).
 * - D3 (a), a bare fence whose first line is the kind (`````\nmindstone-persona-proposal`): a code box
 *   showing the JSON.
 * - D4 (a), JSON on a fence's own info line (````mindstone-persona-proposal {...}`): with words after the
 *   JSON on that line, the shape decides, as D1.
 * - D5 (a), doubled openers in text: an opener just before another is part of it.
 * - D6 (a), a block whose JSON object ends before more text ends there, and that text is read again: when
 *   it never closes (CommonMark runs it to the end of its container), and when the fence that closed it
 *   belongs to a code block that opens in that text (one in the text between, or its closing line itself
 *   when, read with the text after the JSON, that line opens a code block that pairs rightly). CommonMark
 *   would show the JSON raw in a code box that swallows the text after it.
 * - D7 (b), a fence-only line right after a D1, D2 or D6 block's JSON is that block's closing fence where
 *   cutting the block leaves CommonMark pairing that line wrongly: the code block it would open is empty,
 *   never closed, or holds a fence line of its own kind it can't hold (a fence line with an info string, or
 *   a proposal opener with JSON or nothing after its name, after a run of the same character at least as
 *   long; a name in a code line counts only with a JSON object that parses after it, #416 review N1). Worked example, D7f:
 *   `Here it is: ```mindstone-persona-proposal {...}` then ```` ``` ````, `Now run:` and a ```` ```bash ````
 *   block: with the block cut, the lone fence would pair with the bash block's fence and put `Now run:` in
 *   a code box; taken as the block's close, `Now run:` stays text and the bash block stays code. Not after a
 *   line that already closed the block, not before a block of its own (D3), and not when the code block it
 *   would open pairs rightly: no fence line of its own kind in it, only code or an example of the other
 *   fence (`endAfterJson`).
 * - D8 (a), an opener on a lazy line of a blockquote (a line with no `>` of its own, which the parser keeps
 *   in the quote) is read at the quote's parent level: the Console shows it as quote text.
 * - HTML blocks (a), PM ruling: the Console and the connectors show HTML as literal text, so a block in one
 *   is read as in text.
 * - D9 (a), PM ruling: a proposal fence in a list item with nothing in it, whose JSON comes after the list
 *   that holds it, at the margin or at an outer item's indent, with or without empty lines between.
 *   CommonMark ends the item, and the fence with it, before the JSON, and shows the JSON as a paragraph after
 *   an empty code box: raw JSON, no card. The JSON is read as the block's body (a persona's only with the
 *   shape), and the block ends after it as D6 and D7 say (`marginJson`). Main proposed these shapes; the
 *   rest of the reply then renders as it would without the block.
 * Seams (#421 PM stop rule): the departures live in their own functions (D7: `endAfterJson`, `opensOwnKind`;
 * D9: `marginJson`; D1/D2/D4/D5: the text-form readers), and the paragraph break in `cleanCut`, each with
 * its own named checks in scripts/smoke-persona-proposal-block.sh, so any of them can be taken out alone.
 *
 * Cost (#416 review: a denial-of-service fix): a reply with no proposal fence name isn't parsed at all.
 * Otherwise only its first CLASSIFY_LIMIT characters, before any deeply nested line (DEEP_NESTING), are
 * read, a piece at a time, cut at settled lines (`Settle`): the stored reply in windows, a stream the lines
 * after the last settled one (ReplyStreamFilter), with READ_RESHAPES blocks a read. Past a limit the reply
 * is read fail safe (UNREAD_PROPOSAL_NOTE), or, past RESHAPE_LIMIT blocks, cut (RESHAPE_LIMIT_NOTE); a
 * stream holds at the same place, so the stored reply starts with what was streamed.
 */

const PROPOSAL_KINDS = "memory|calendar|persona|skill|network|name";
/** The proposal kinds, as a list. */
export const PROPOSAL_KIND_NAMES: readonly string[] = PROPOSAL_KINDS.split("|");
/** The kind's name after a fence run: an optional space (SP1) and an optional language word before it. */
const NAME = `[ \\t]*(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-`;
const KIND_INFO = new RegExp(`^(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal$`, "i");
const KIND_INFO_WITH_JSON = new RegExp(`^(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal[ \\t]*\\{`, "i");
/** A proposal opener in text, not right after another backtick or tilde. */
const TEXT_OPENER = new RegExp(`(?<![\`~])(?:\`{3,}|~{3,})${NAME}(${PROPOSAL_KINDS})-proposal(?![A-Za-z0-9_-])`, "gi");
/**
 * A proposal opener in a code line that could start a block written in text (a brace or nothing after it),
 * its fence run captured: for "does this code block hold a fence of its own kind" (D7). `opensOwnKind` counts
 * one only with a JSON object that parses after it (#416 review: a name in a code line isn't one).
 */
const ANY_OPENER = new RegExp(`(?<![\`~])(\`{3,}|~{3,})${NAME}(?:${PROPOSAL_KINDS})-proposal(?![A-Za-z0-9_-])[ \\t]*(?:\\{|\\r?$)`, "gi");
/** A line that opens a proposal fence (optionally with its JSON after it): the second of a doubled opener. */
const OPENER_LINE = new RegExp(`^[ \\t]*(?:\`{3,}|~{3,})${NAME}(${PROPOSAL_KINDS})-proposal(?:[ \\t]*\\{.*|[ \\t]*)\\r?$`, "i");
/**
 * One opener, read at its fence run's start (sticky): `stripTrailingOpeners` finds each trailing opener's run
 * from the end by index and reads it once (#416 review: a one-pattern form, `(?:opener)+$`, restarted at every
 * opener of a run and was quadratic on a run of them followed by words).
 */
const LAST_OPENER = new RegExp(`(?:\`{3,}|~{3,})${NAME}(?:${PROPOSAL_KINDS})-proposal`, "iy");
/** Fence runs (and the spaces between them) at the start of a line's rest. */
const LEADING_FENCE_RUNS = /^[ \t]*(?:(?:`{3,}|~{3,})[ \t]*)*/;
/** A line that is only a fence run, at any indent (D7). */
const FENCE_ONLY_LINE = /^[ \t]*(?:`{3,}|~{3,})[ \t]*\r?$/;
/** A line that starts a list item (at any indent): a block cut from it, or from under it, leaves a hard line break. */
const LIST_ITEM_LINE = /^[ \t]*(?:[-*+]|\d{1,9}[.)])(?:[ \t]|$)/;
/** A line with its own blockquote marker: an opener on it is quoted (an example); on a lazy line it isn't (D8). */
const QUOTED_LINE = /^[ \t]{0,3}>/;
/**
 * Blocks, at most, per reply (the text is parsed again after each cut). The reply is cut at the block
 * that would pass it: the stored reply is the text before it and
 * RESHAPE_LIMIT_NOTE (the rest, text included, isn't shown or stored), and a stream holds from there, so
 * what was shown is the start of the stored reply.
 */
export const RESHAPE_LIMIT = 16;
export const RESHAPE_LIMIT_NOTE = "(This reply was too long to show in full; ask me to continue.)";
/**
 * The reply couldn't be read within the classifier's limits (below): nothing in it is proposed, the
 * rest of it is shown as written, and it ends with this note (PM ruling: fail safe).
 */
export const UNREAD_PROPOSAL_NOTE = "(I couldn't read a proposal in that reply; ask me again.)";
/** A proposal fence's name: a reply (or piece) without one has no block, and isn't parsed at all. */
export const ANY_PROPOSAL_NAME = new RegExp(`mindstone-(?:${PROPOSAL_KINDS})-proposal`, "i");
/**
 * The patterns built at load time, by name, for `smoke:persona-proposal-perf`, which times every pattern on
 * the streaming path on adversarial input (#416 PM ruling). Pattern literals it finds in the source itself.
 */
export const PROPOSAL_PATTERNS: Readonly<Record<string, RegExp>> = { KIND_INFO, KIND_INFO_WITH_JSON, TEXT_OPENER, ANY_OPENER, OPENER_LINE, LAST_OPENER, ANY_PROPOSAL_NAME };
/**
 * Nesting micromark parses in superlinear time (#416 review: 100,000 `>` took 8.5 s): a quote 33 deep,
 * a list marker indented 64 columns, or 256 `[` in a row. Text from the first line with one is never
 * parsed: a reply with a proposal fence name after it is read fail safe (UNREAD_PROPOSAL_NOTE).
 */
// Each repetition ends on its `>`, so a failed match fails at once: no space can be read two ways (the
// earlier `(?:[ \t]{0,3}>[ \t]?){33}` was exponential on `> > > …`, #416 review).
const DEEP_NESTING = /^[ \t]{0,3}>(?:[ \t]{0,4}>){32}|^[ \t]{64,}(?:[-*+]|\d{1,9}[.)])(?:[ \t]|$)|\[{256}/m;
/**
 * How far into a reply proposals are read: its complete lines within the first CLASSIFY_LIMIT
 * characters. A proposal fence name after that, or a block still undecided there, and the reply is read
 * fail safe (UNREAD_PROPOSAL_NOTE). Together with the limits below, it bounds the parsing a reply can
 * cause (#416 review: a denial-of-service fix): see `splitProposalBlocks`.
 */
export const CLASSIFY_LIMIT = 24_000;
/** Blocks per read (a window, or a stream's read of its unsettled lines), each cut and the text parsed again: past them the read must settle before the next block, else it is fail safe. */
const READ_RESHAPES = 4;
/**
 * Unsettled text with a proposal fence name in it that a stream reads again on a new line, at most. A read
 * of it parses up to READ_RESHAPES + 2 times (once, after each cut, for its settled line): 12,000 characters,
 * about 10 to 12 ms of CPU on the reference machine (the perf smoke's push bound is 15 ms). Past it the
 * stream holds until the reply ends, and the stored reply is shown then; the gateway says so after a second
 * (`ReplyStreamFilter.holding`).
 */
export const STREAM_UNSETTLED_LIMIT = 2_000;
/** The most text, with no fence name in it, a stream parses in one push to find a settled line: the same 12,000 characters. */
export const STREAM_SETTLE_TRY_LIMIT = (READ_RESHAPES + 2) * STREAM_UNSETTLED_LIMIT;

export type ProposalBlock = { kind: string; body: string; unterminated?: boolean };

type Region = { start: number; end: number; block?: ProposalBlock };

type Parsed = {
  /** Real proposal fences: [start, end), the kind, where the body is, and whether a closing fence ended it. */
  fences: Array<{ start: number; end: number; kind: string; bodyStart: number; bodyEnd: number; closed: boolean; withJson: boolean }>;
  /** Code the parser shows as code (indented blocks, fences that aren't proposals): examples. */
  codeRanges: Array<[number, number]>;
  /** Blockquotes: an opener on a line with its own `>` is an example (D8 for the rest). */
  quoteRanges: Array<[number, number]>;
  /** Containers a stream can't settle inside: quotes, lists, code, HTML blocks, real fences. */
  containerRanges: Array<[number, number]>;
  /** HTML blocks: shown as literal text, so a line in one is in no list (the paragraph-break cut). */
  htmlRanges: Array<[number, number]>;
  /** Lists, at any depth: a block cut from inside one leaves a hard line break, not an empty line (PM ruling). */
  listRanges: Array<[number, number]>;
  /** An ordinary fence still open at the end of the text, at the top level: the stream's line being written is its content. */
  openOrdinaryFence: boolean;
  /** Where a top-level list item starts, at the margin: a stream can settle there (see `settle`). */
  topItemStarts: Set<number>;
  /** Fences that aren't proposals: where they start, whether a closing fence ended them, and whether they wrap a proposal's example (D7). */
  ordinaryFences: Array<{ start: number; end: number; closed: boolean; pairsWrongly: boolean }>;
};

/** Where the JSON object that `text` starts with ends (just past its `}`), or -1 when it doesn't end in `text`. */
export function jsonObjectEnd(text: string): number {
  let depth = 0;
  let inString = false;
  for (let at = 0; at < text.length; at += 1) {
    const char = text[at]!;
    if (inString) {
      if (char === "\\") at += 1;
      else if (char === '"') inString = false;
    } else if (char === '"') inString = true;
    else if (char === "{") depth += 1;
    else if (char === "}") {
      depth -= 1;
      if (depth === 0) return at + 1;
    }
  }
  return -1;
}

/** Any openers at the end of `text` taken off: they and the one after them are one block (D5). */
export function stripTrailingOpeners(text: string): string {
  if (!ANY_PROPOSAL_NAME.test(text)) return text;
  // By index, one opener at a time from the end: each character is looked at a bounded number of times.
  let end = text.length;
  for (;;) {
    // A trailing opener's fence run is the last run of backticks or tildes before `end` (nothing after a run,
    // up to the end of the name, has either). Scanned back by hand: `lastIndexOf` of a character the text
    // lacks would scan all of it on every step.
    let last = end - 1;
    while (last >= 0 && text[last] !== "`" && text[last] !== "~") last -= 1;
    if (last < 0) break;
    let start = last;
    while (start > 0 && text[start - 1] === text[last]) start -= 1;
    // Right after the other fence character it isn't an opener (as TEXT_OPENER reads it).
    if (start > 0 && (text[start - 1] === "`" || text[start - 1] === "~")) break;
    LAST_OPENER.lastIndex = start;
    if (!LAST_OPENER.test(text)) break;
    let after = LAST_OPENER.lastIndex;
    while (after < end && (text[after] === " " || text[after] === "\t")) after += 1;
    if (after !== end) break;
    end = start;
    while (end > 0 && (text[end - 1] === " " || text[end - 1] === "\t")) end -= 1;
  }
  return end === text.length ? text : text.slice(0, end);
}

/** `text` without the given characters at its end: a loop, not `/[…]+$/`, which is quadratic on long runs. */
export function trimEndOf(text: string, chars: string): string {
  let end = text.length;
  while (end > 0 && chars.includes(text[end - 1]!)) end -= 1;
  return end === text.length ? text : text.slice(0, end);
}

/** A line break as CommonMark reads one: a line feed, or a carriage return not followed by one. */
const LINE_BREAK = /\r(?!\n)|\n/g;

function lineStart(text: string, at: number): number {
  // Back from `at` to the last line break before it (a CRLF's LF, or a carriage return on its own).
  for (let index = Math.min(at, text.length) - 1; index >= 0; index -= 1) {
    const char = text[index];
    if (char === "\n" || (char === "\r" && text[index + 1] !== "\n")) return index + 1;
  }
  return 0;
}

function lineEnd(text: string, at: number): number {
  LINE_BREAK.lastIndex = at;
  const match = LINE_BREAK.exec(text);
  return match ? match.index : text.length;
}

/** Where the last line break ends a line in `text` (as CommonMark reads it), or -1. */
export function lastLineBreak(text: string): number {
  // The later of the last line feed and the last carriage return: a CRLF's LF is after its CR.
  return Math.max(text.lastIndexOf("\n"), text.lastIndexOf("\r"));
}

/**
 * Characters parsed since the process started, for `smoke:persona-proposal-perf`'s check that the parsing over a
 * whole reply is linear in its length (#416 PM ruling). Only ever added to.
 */
export const PARSE_COUNT = { characters: 0 };

/** The parse of `text`: real proposal fences, examples, and the containers a stream can't settle in. */
function parseReply(text: string): Parsed {
  PARSE_COUNT.characters += text.length;
  const source = text;
  // micromark drops a byte-order mark at the very start, so its offsets are one short after one.
  const shift = source.startsWith("\uFEFF") ? 1 : 0;
  const events = postprocess(parse().document().write(preprocess()(source, undefined, true)));
  if (shift) {
    for (const [kind, token] of events) {
      if (kind === "enter") {
        token.start = { ...token.start, offset: token.start.offset + shift };
        token.end = { ...token.end, offset: token.end.offset + shift };
      }
    }
  }
  const fences: Parsed["fences"] = [];
  const ordinaryFences: Parsed["ordinaryFences"] = [];
  const codeRanges: Array<[number, number]> = [];
  const quoteRanges: Array<[number, number]> = [];
  const containerRanges: Array<[number, number]> = [];
  const htmlRanges: Array<[number, number]> = [];
  const listRanges: Array<[number, number]> = [];
  let quoteDepth = 0;
  let listDepth = 0;
  let openOrdinaryFence = false;
  const topItemStarts = new Set<number>();
  // A block open at the end reaches the text's very end (a container closed by a blank line doesn't).
  const textEnd = source.length;
  for (let index = 0; index < events.length; index += 1) {
    const [kind, token] = events[index]!;
    const start = token.start.offset;
    const end = token.end.offset;
    if (token.type === "blockQuote") {
      if (kind === "enter") {
        quoteDepth += 1;
        quoteRanges.push([start, end]);
        containerRanges.push([start, end]);
      } else quoteDepth -= 1;
      continue;
    }
    if (token.type === "listOrdered" || token.type === "listUnordered") {
      if (kind === "enter") {
        containerRanges.push([start, end]);
        listRanges.push([start, end]);
      }
      listDepth += kind === "enter" ? 1 : -1;
      continue;
    }
    if (kind !== "enter") continue;
    if (token.type === "listItemPrefix" && listDepth === 1 && quoteDepth === 0 && lineStart(source, start) === start) {
      topItemStarts.add(start);
      continue;
    }
    if (token.type === "codeIndented") {
      codeRanges.push([start, end]);
      containerRanges.push([start, end]);
      continue;
    }
    if (token.type === "htmlFlow") {
      // Shown as literal text (PM ruling): read as text, but not a place a stream can settle in.
      containerRanges.push([start, end]);
      htmlRanges.push([start, end]);
      continue;
    }
    if (token.type !== "codeFenced") continue;
    containerRanges.push([start, end]);
    // The fence's tokens up to its exit: the opening fence (info, meta), and a closing fence if any.
    let info = "";
    let openerEnd = start;
    let fenceTokens = 0;
    let at = index + 1;
    for (; at < events.length; at += 1) {
      const [innerKind, inner] = events[at]!;
      if (inner.type === "codeFenced" && innerKind === "exit") break;
      if (inner.type === "codeFencedFence" && innerKind === "enter") {
        fenceTokens += 1;
        if (fenceTokens === 1) openerEnd = inner.end.offset;
      }
      if ((inner.type === "codeFencedFenceInfo" || inner.type === "codeFencedFenceMeta") && innerKind === "enter" && fenceTokens === 1) {
        info += `${info ? " " : ""}${source.slice(inner.start.offset, inner.end.offset)}`;
      }
    }
    const closed = fenceTokens >= 2;
    // The closing fence's start, for the body's end.
    let closeStart = end;
    if (closed) {
      for (let back = at - 1; back > index; back -= 1) {
        const [innerKind, inner] = events[back]!;
        if (inner.type === "codeFencedFence" && innerKind === "enter") { closeStart = inner.start.offset; break; }
      }
    }
    const contentStart = Math.min(lineEnd(source, openerEnd) + 1, end);
    const real = quoteDepth === 0;
    const named = KIND_INFO.exec(info.trim())?.[1];
    const withJson = KIND_INFO_WITH_JSON.exec(info.trim())?.[1];
    // D3: a bare fence whose first line is the kind.
    const firstLineEnd = lineEnd(source, contentStart);
    const kindOnNextLine = !info.trim() && contentStart < closeStart ? KIND_INFO.exec(source.slice(contentStart, firstLineEnd).trim())?.[1] : undefined;
    const kindName = (named ?? withJson ?? kindOnNextLine)?.toLowerCase();
    if (real && kindName) {
      // D4: the JSON on the info line is the body's start.
      const bodyStart = withJson ? start + source.slice(start, openerEnd).search(/\{/) : kindOnNextLine ? Math.min(firstLineEnd + 1, closeStart) : contentStart;
      fences.push({ start, end, kind: kindName, bodyStart, bodyEnd: closeStart, closed, withJson: Boolean(withJson) });
    } else {
      codeRanges.push([start, end]);
      const content = source.slice(contentStart, closeStart);
      // Empty, or holding a line that opens a fence of its own kind it can't hold (an info string or a
      // proposal opener after a run of the same character, at least as long): read after a block's JSON,
      // this is the block's closing fence paired with a later fence (D7).
      const pairsWrongly = !content.trim() || opensOwnKind(source.slice(start, openerEnd), content);
      ordinaryFences.push({ start, end, closed, pairsWrongly });
      // Open at the end and at the top level: the line being written is its content or its closing fence.
      // (In a quote or a list, a line can end the container, and the fence with it.)
      if (!closed && end >= textEnd && quoteDepth === 0 && listDepth === 0) openOrdinaryFence = true;
      // A bare fence with nothing in it yet may still name its kind on the next line (D3).
      if (!closed && !info.trim() && contentStart >= textEnd) fences.push({ start, end, kind: "", bodyStart: end, bodyEnd: end, closed, withJson: false });
    }
  }
  return { fences, codeRanges, quoteRanges, containerRanges, htmlRanges, listRanges, openOrdinaryFence, ordinaryFences, topItemStarts };
}

/**
 * Content holding a fence line with an info string, or a proposal opener, after a run of the code block's own
 * character at least as long: a code block can't hold one (its closing fence closes the outer block), so the
 * code block is a block's closing fence paired with a later fence. An example of the other fence, or a
 * shorter run (````` ```` ````` around ```` ``` ````), doesn't count: a wrapper holds those.
 */
function opensOwnKind(openerLine: string, content: string): boolean {
  const run = /(`{3,}|~{3,})/.exec(openerLine)?.[1] ?? "";
  // Openers checked for JSON after them, at most: past that, CommonMark's pairing stands (a bound on the work
  // a crafted code block can cause; a real one holds a few at most).
  let candidates = 16;
  let offset = 0;
  for (const line of content.split(/\r\n|\r|\n/)) {
    const lineAt = offset;
    offset += line.length;
    offset += content.startsWith("\r\n", offset) ? 2 : 1;
    const fence = /^[ \t]{0,3}(`{3,}|~{3,})[ \t]*(\S.*)?$/.exec(line);
    if (fence?.[2] && fence[1]![0] === run[0] && fence[1]!.length >= run.length) return true;
    ANY_OPENER.lastIndex = 0;
    for (let match = ANY_OPENER.exec(line); match; match = ANY_OPENER.exec(line)) {
      if (match[1]![0] !== run[0] || match[1]!.length < run.length) continue;
      // Only a block written in text counts: a JSON object that parses after the name, on its line (D1) or
      // from the next line (D2). The name in a code line (`grep -n '```mindstone-persona-proposal {' notes.md`,
      // `# open it with ```mindstone-persona-proposal`) isn't one (#416 review N1).
      if (candidates-- <= 0) return false;
      const from = match[0].endsWith("{") ? line.slice(match.index + match[0].length - 1) : content.slice(lineAt + line.length, lineAt + line.length + 8_192).trimStart();
      const end = from.startsWith("{") ? jsonObjectEnd(from.slice(0, 8_192)) : -1;
      if (end < 0) continue;
      try {
        JSON.parse(from.slice(0, end));
        return true;
      } catch {
        // Not JSON: a mention.
      }
    }
  }
  return false;
}

const inRanges = (ranges: Array<[number, number]>, at: number) => ranges.some(([from, to]) => at >= from && at < to);

/** An opener the parser shows as an example: in code, or on a quote line with its own `>` (a lazy line isn't, D8). */
function isExample(parsed: Parsed, text: string, at: number): boolean {
  if (inRanges(parsed.codeRanges, at)) return true;
  if (!inRanges(parsed.quoteRanges, at)) return false;
  return QUOTED_LINE.test(text.slice(lineStart(text, at), at + 1));
}

/** The body from `bodyStart`, with doubled openers at its start dropped (D5). */
function bodyOffset(text: string, bodyStart: number, bodyEnd: number): number {
  let at = bodyStart;
  for (;;) {
    while (at < bodyEnd && /\s/.test(text[at]!)) at += 1;
    const end = lineEnd(text, at);
    const line = text.slice(at, Math.min(end, bodyEnd));
    if (!OPENER_LINE.test(line)) return at;
    const brace = line.indexOf("{");
    if (brace >= 0) return at + brace;
    at = Math.min(end + 1, bodyEnd);
  }
}

/**
 * Where a block ending at its JSON ends (D6, D7): past fence runs after the JSON on its line, and past
 * the next line when it is only a fence and is the block's closing fence. `undefined` when the JSON's
 * line or the next line isn't in the text yet, or a code block it would open is still open (the stream
 * holds it); otherwise the end, whether words follow on the line, and whether a fence line was taken.
 */
function endAfterJson(text: string, jsonEnd: number, stream: boolean, parsed: Parsed): { end: number; words: boolean; tookFence: boolean } | undefined {
  // A region ends before a CRLF's CR, which stays with the line break (render keeps it).
  const beforeBreak = (at: number) => (text[at] === "\n" && text[at - 1] === "\r" ? at - 1 : at);
  const le = lineEnd(text, jsonEnd);
  const rest = text.slice(jsonEnd, le);
  const runs = LEADING_FENCE_RUNS.exec(rest)![0].length;
  if (rest.slice(runs).replace(/\r$/, "").trim()) return { end: jsonEnd + runs, words: true, tookFence: false };
  if (le >= text.length) return stream ? undefined : { end: le, words: false, tookFence: false };
  const next = lineEnd(text, le + 1);
  if (stream && next >= text.length) return undefined;
  if (!FENCE_ONLY_LINE.test(text.slice(le + 1, next))) return { end: beforeBreak(le), words: false, tookFence: false };
  // D7, where CommonMark's own pairing breaks: a fence-only line after the JSON opens, to CommonMark, a code
  // block that is empty or holds a fence line with an info string or a proposal opener (the block's closing
  // fence paired with the next fence: a real block, or the text between, would be shown as code). Then it is the block's
  // closing fence. Anywhere else CommonMark's reading stands: after a line that already closed the block
  // (`{…}````), and for a closed code block that pairs rightly: one holding only code, or an example of the
  // other fence with no fence line of its own kind (a wrapper). Still open at the end
  // of a stream: later lines decide.
  if (/(?:`{3,}|~{3,})/.test(rest.slice(0, runs))) return { end: beforeBreak(le), words: false, tookFence: false };
  // A real block starts there (D3: a bare fence whose first line is the kind): CommonMark's reading stands.
  if (parsed.fences.some((fence) => fence.kind && lineStart(text, fence.start) === le + 1)) return { end: beforeBreak(le), words: false, tookFence: false };
  const opened = parsed.ordinaryFences.find((fence) => lineStart(text, fence.start) === le + 1);
  if (opened && stream && !opened.closed && opened.end >= text.length) return undefined;
  if (opened?.closed && !opened.pairsWrongly) return { end: beforeBreak(le), words: false, tookFence: false };
  return { end: beforeBreak(next), words: false, tookFence: true };
}

/**
 * D9 (a), #416 PM ruling: a proposal fence in a list item with nothing in it, whose item (the innermost list
 * holding it) ends before its JSON: the JSON comes after that list, at the margin or at an outer item's
 * indent, with or without empty lines between. CommonMark shows the fence as an empty code box and the JSON
 * as a paragraph (raw JSON, no card), so the JSON is read as the block's body, and the block ends after it as
 * D6/D7 say. Not when CommonMark shows the JSON as code or quote (an example), and a persona's only with the
 * shape, as every text form (PM ruling). `"hold"` while a stream hasn't seen the JSON's end, or the line after
 * it.
 */
function marginJson(masked: string, fence: Parsed["fences"][number], bodyStart: number, stream: boolean, parsed: Parsed): Region | "hold" | undefined {
  if (fence.end >= masked.length || masked.slice(bodyStart, fence.bodyEnd).trim()) return undefined;
  // The innermost list holding the fence (#416 review: the outermost one missed JSON at an outer item's indent).
  let holding: [number, number] | undefined;
  for (const range of parsed.listRanges) if (fence.start >= range[0] && fence.start < range[1] && (!holding || range[0] >= holding[0])) holding = range;
  if (!holding) return undefined;
  NON_SPACE.lastIndex = fence.end;
  const jsonStart = NON_SPACE.exec(masked)?.index ?? masked.length;
  if (jsonStart >= masked.length) return stream ? "hold" : undefined;
  // Past the list that holds the fence; empty lines between change nothing (#416 review: main read those too).
  if (masked[jsonStart] !== "{" || jsonStart < holding[1]) return undefined;
  if (isExample(parsed, masked, jsonStart)) return undefined;
  const end = jsonObjectEnd(masked.slice(jsonStart));
  if (end < 0) return stream ? "hold" : undefined;
  const json = masked.slice(jsonStart, jsonStart + end);
  // A persona's JSON only with a persona's shape (#416 review nit 1), as D1, D2 and D4 read it.
  if (!textFormIsBlock(fence.kind, json, false)) return undefined;
  const after = endAfterJson(masked, jsonStart + end, stream, parsed);
  if (!after) return "hold";
  if (after.words) return undefined;
  return { start: fence.start, end: after.end, block: { kind: fence.kind, body: json } };
}

function personaShaped(json: string): boolean {
  try {
    return hasPersonaProposalShape(JSON.parse(json));
  } catch {
    return false;
  }
}

/** A text-form block (D1, D2, D4 with words) is read as a block: a persona's only with the shape (PM ruling); another kind's without words after it. */
function textFormIsBlock(kind: string, json: string, words: boolean): boolean {
  return kind === "persona" ? personaShaped(json) : !words;
}

type ClassifyOptions = {
  /** Hold what later lines could still change (the text is a reply's complete lines so far). */
  hold?: boolean;
  /** Stop at READ_RESHAPES re-parses in this read. */
  readLimit?: boolean;
  reshapesBefore?: number;
};

type Classified = {
  text: string;
  blocks: ProposalBlock[];
  /** What was taken out of the text: [start, end) of each region, in the text read (#416 PM rule (b), for its test). */
  spans: Array<[number, number]>;
  held?: boolean;
  /** Held on a proposal fence open to the end at the top level: only a line with a fence character can decide it. */
  heldOpenFence?: boolean;
  /** Stopped at a limit: RESHAPE_LIMIT for the whole reply, or this read's READ_RESHAPES. */
  capped?: "reshape" | "read";
  openOrdinaryFence?: boolean;
  settle?: Settle;
  /** Held or capped: where the line it stopped on starts, and the text before that line. */
  stoppedLine?: number;
  textBeforeStop?: string;
  /** Characters parsed (every pass). */
  parsedChars: number;
  /** The text ends where a block that was its lines' whole text was cut: the line break after it, still to come, goes with it. */
  endsWithCut?: boolean;
};

/**
 * The reply split into its text and its proposal blocks (#416).
 *
 * Read in pieces that end at settled lines (see `Settle`): a final read takes the reply a window at a
 * time, and a stream (`stream`, with `reshapesBefore` from `ReplyStreamFilter`) reads
 * the complete lines after the text it froze. Each piece reads the same as it would in the whole reply,
 * so the stream and the stored reply decide every block the same way, and no piece is parsed again
 * past its own lines (#416 review: the cost stays close to linear).
 *
 * `stream`: the text is the complete lines of a reply still being written. A block whose classification
 * later lines could still change (an unclosed real fence, a same-line JSON or opener whose end or next
 * line isn't here yet) is held: the result stops where it starts, and `held` is set.
 */
export function splitProposalBlocks(
  replyText: string,
  options: { stream?: boolean; reshapesBefore?: number } = {},
): Omit<Classified, "parsedChars"> & { cut?: boolean; unread?: boolean } {
  if (options.stream) return classify(replyText, { hold: true, readLimit: true, reshapesBefore: options.reshapesBefore });
  // No proposal fence name: no block, nothing to parse (the common case).
  if (!ANY_PROPOSAL_NAME.test(replyText)) return { text: replyText, blocks: [], spans: [] };
  const end = readableEnd(replyText);
  const tail = replyText.slice(end);
  const read = readPieces(replyText.slice(0, end), end < replyText.length);
  if (read.cut) return { text: `${read.text.trimEnd()}\n\n${RESHAPE_LIMIT_NOTE}`, blocks: read.blocks, spans: read.spans, cut: true };
  // Fail safe: a piece over its limits, a block undecided where reading stops, or a fence name past it.
  // Nothing is proposed, the rest is shown as written, and the note says so.
  if (read.stoppedAt !== undefined || ANY_PROPOSAL_NAME.test(tail)) {
    const at = read.stoppedAt ?? end;
    return { text: `${`${read.text}${replyText.slice(at)}`.trimEnd()}\n\n${UNREAD_PROPOSAL_NOTE}`, blocks: [], spans: read.spans, unread: true };
  }
  return { text: `${read.text}${tail}`, blocks: read.blocks, spans: read.spans, ...(read.openOrdinaryFence ? { openOrdinaryFence: true } : {}) };
}

/**
 * Where the part of a reply proposals are read in ends: after its complete lines within CLASSIFY_LIMIT,
 * and before the first line with DEEP_NESTING (before the whole line break). Both depend only on the text
 * up to there, so a stream finds the same place.
 */
export function readableEnd(text: string, scanFrom = 0): number {
  let end = text.length;
  if (text.length > CLASSIFY_LIMIT) end = completeLinesEnd(text, CLASSIFY_LIMIT);
  // `scanFrom`: the text before it is known to have no deeply nested line (a stream's earlier lines).
  const from = lineStart(text, Math.min(scanFrom, end));
  const deep = DEEP_NESTING.exec(text.slice(from, end));
  if (deep) end = Math.min(end, completeLinesEnd(text, lineStart(text, from + deep.index)));
  return end;
}

/** The end of the complete lines before `limit` (before the whole line break: a CRLF's CR too), or 0. */
function completeLinesEnd(text: string, limit: number): number {
  const lb = lastLineBreak(text.slice(0, limit));
  if (lb < 0) return 0;
  return text[lb] === "\n" && text[lb - 1] === "\r" ? lb - 1 : lb;
}

/**
 * The readable part classified a window at a time (see `Settle`). `more`: the reply goes on after it, so
 * what its last lines leave undecided is held. Returns the text so far; `stoppedAt` when the rest is to
 * be shown as written (fail safe): a window that needs more than READ_RESHAPES re-parses with no settled
 * line before the block that would pass it, or a block still held at the end. Then the text is what a
 * stream could have shown from the last settled line (its longest read, STREAM_UNSETTLED_LIMIT), so the
 * stored reply starts with whatever was streamed.
 */
function readPieces(text: string, more: boolean): { text: string; blocks: ProposalBlock[]; spans: Array<[number, number]>; cut?: boolean; stoppedAt?: number; openOrdinaryFence?: boolean } {
  let at = 0;
  let frozen = "";
  let reshapes = 0;
  const blocks: ProposalBlock[] = [];
  const spans: Array<[number, number]> = [];
  const add = (read: { blocks: ProposalBlock[]; spans: Array<[number, number]> }) => {
    blocks.push(...read.blocks);
    spans.push(...read.spans.map(([start, end]) => [at + start, at + end] as [number, number]));
  };
  // The spans before a stop: the regions that end before the line it stopped on.
  const before = (read: Classified) => [...spans, ...read.spans.filter(([start]) => start < read.stoppedLine!).map(([start, end]) => [at + start, at + end] as [number, number])];
  let size = FINAL_WINDOW;
  const stop = (read: Classified) => ({ text: `${frozen}${read.textBeforeStop!}`, blocks: [], spans: before(read), stoppedAt: at + read.stoppedLine! });
  const failSafe = () => {
    // A stream's longest read from here: its unsettled limit, in complete lines.
    const rest = text.slice(at);
    const piece = rest.length <= STREAM_UNSETTLED_LIMIT ? rest : rest.slice(0, completeLinesEnd(rest, STREAM_UNSETTLED_LIMIT));
    const read = classify(piece, { hold: true, readLimit: true, reshapesBefore: reshapes });
    if (read.stoppedLine !== undefined) return stop(read);
    add({ blocks: [], spans: read.spans });
    return { text: `${frozen}${read.text}`, blocks: [], spans, stoppedAt: at + piece.length };
  };
  // Characters parsed since the last settled line (windows read again, larger, when none settles).
  let unsettledParsed = 0;
  for (;;) {
    const rest = text.slice(at);
    // No fence name left: the rest has no block and reads as written.
    if (!ANY_PROPOSAL_NAME.test(rest) && !(more && FENCE_ONLY_LINE.test(rest.slice(lineStart(rest, rest.length))))) {
      return { text: `${frozen}${rest}`, blocks, spans };
    }
    const whole = rest.length <= size;
    const piece = whole ? rest : rest.slice(0, completeLinesEnd(rest, size));
    // A read parses its piece at most READ_RESHAPES + 2 times (once, after each cut, and for its settled
    // line). Past the parse budget (#416 PM ruling) for text read with no settled line found, it is read
    // fail safe from the last settled line.
    if (unsettledParsed + piece.length * (READ_RESHAPES + 2) > PARSE_BUDGET) return failSafe();
    const read = classify(piece, { hold: !whole || more, readLimit: true, reshapesBefore: reshapes });
    unsettledParsed += read.parsedChars;
    if (read.capped === "reshape") {
      add(read);
      return { text: `${frozen}${read.text}`, blocks, spans, cut: true };
    }
    if (whole && !read.capped) {
      if (read.held) return stop(read);
      add(read);
      return { text: `${frozen}${read.text}`, blocks, spans, ...(read.openOrdinaryFence ? { openOrdinaryFence: true } : {}) };
    }
    if (read.settle) {
      frozen += read.settle.text;
      add(read.settle);
      at += read.settle.at;
      reshapes = read.settle.reshapes;
      size = FINAL_WINDOW;
      unsettledParsed = 0;
      continue;
    }
    // Over this read's re-parses with no settled line before: fail safe.
    if (read.capped === "read") return failSafe();
    // No settled line in it, but nothing after it can change how it reads: no fence character (no code
    // block can open or close), so no fence name either, and no setext underline on the next line. Its
    // reading stands and the rest reads as written (#416: a block over a long sub-list re-read whole).
    if (!more && !read.held && !read.openOrdinaryFence && !read.endsWithCut) {
      const after = rest.slice(piece.length);
      if (!/[`~]/.test(after) && !SETEXT_NEXT.test(after)) {
        add(read);
        return { text: `${frozen}${read.text}${after}`, blocks, spans };
      }
    }
    // No settled line in it (a long quote, say): a larger window.
    size *= 2;
  }
}

/**
 * Characters a stored reply's read may parse with no settled line found (a window, read again and larger
 * when none settles, and again after each cut): a window that could take it past this is read fail safe
 * from the last settled line instead. Reading that settles as it goes resets it, and is bounded by
 * CLASSIFY_LIMIT, the windows and RESHAPE_LIMIT; long text with no settled line before a fence name reaches it.
 */
const PARSE_BUDGET = 6 * CLASSIFY_LIMIT;

/** A setext underline as the first line of the text after a window (it would make the window's last line a heading). */
const SETEXT_NEXT = /^(?:\r\n|\r|\n)[ \t]{0,3}(?:=+|-+)[ \t]*(?:\r\n|\r|\n|$)/;

/** The text a final read classifies at a time (doubled when it has no settled line, up to the readable part). */
const FINAL_WINDOW = 2_048;

function classify(replyText: string, options: ClassifyOptions): Classified {
  const stream = options.hold === true;
  // The text as it reads with the blocks so far cut out (#416 PM rule (b): what is shown is the reply with
  // each block cut out cleanly), and where each cut was, to map its positions back to `replyText`.
  let masked = replyText;
  // Each cut removed `length` characters at `at` and put `inserted` characters (the paragraph break) there.
  const cuts: Array<{ at: number; length: number; inserted: number }> = [];
  const toOriginal = (at: number) => {
    let position = at;
    for (let index = cuts.length - 1; index >= 0; index -= 1) {
      const cut = cuts[index]!;
      if (position >= cut.at + cut.inserted) position += cut.length - cut.inserted;
      // Inside the break a cut put in (never a settled line: an empty line, or the middle of one): after the cut.
      else if (position > cut.at) position = cut.at + cut.length;
    }
    return position;
  };
  const regions: Array<Region & { original: [number, number] }> = [];
  let stale = false;
  let endsWithCut = false;
  let cursor = 0;
  let heldAt = -1;
  // Held on a proposal fence open to the end at the top level (no list or quote around it).
  let heldOpenFence = false;
  let capped: Classified["capped"];
  let readReshapes = 0;
  let parsed = parseReply(masked);
  let parsedChars = masked.length;
  let reshapes = options.reshapesBefore ?? 0;
  // Each pass handles the first candidate at or after `cursor`. A region is cut out of the text, and the
  // text is parsed again before the next candidate is read.
  for (let guard = 0; guard < 100_000; guard += 1) {
    // No fence name left (and, when holding, no bare fence at the end whose next line may name its kind, D3).
    if (!ANY_PROPOSAL_NAME.test(masked.slice(cursor)) && !(stream && FENCE_ONLY_LINE.test(masked.slice(lineStart(masked, masked.length))))) break;
    if (stale) {
      parsed = parseReply(masked);
      parsedChars += masked.length;
      stale = false;
    }
    const fence = parsed.fences.find((item) => item.start >= cursor);
    let textMatch: RegExpExecArray | undefined;
    TEXT_OPENER.lastIndex = cursor;
    for (let match = TEXT_OPENER.exec(masked); match; match = TEXT_OPENER.exec(masked)) {
      if (isExample(parsed, masked, match.index) || parsed.fences.some((item) => match!.index >= item.start && match!.index < item.end)) continue;
      textMatch = match;
      break;
    }
    if (!fence && !textMatch) break;
    let region: Region | undefined;
    if (fence && (!textMatch || fence.start <= textMatch.index)) {
      if (!fence.kind) {
        // A bare fence at the end with nothing in it yet (D3): only the next line decides.
        if (stream) { heldAt = fence.start; break; }
        cursor = fence.end;
        continue;
      }
      const bodyStart = bodyOffset(masked, fence.bodyStart, fence.bodyEnd);
      const open = !fence.closed;
      if (stream && open && fence.end >= masked.length) {
        heldAt = fence.start;
        heldOpenFence = !parsed.containerRanges.some(([from, to]) => from < fence.start && fence.start < to);
        break;
      }
      // D9: a list item's proposal fence with nothing in it, ended by its item at JSON back at the margin.
      const margin = open && !fence.withJson ? marginJson(masked, fence, bodyStart, stream, parsed) : undefined;
      if (margin === "hold") { heldAt = fence.start; break; }
      if (margin) region = margin;
      else {
        const brace = masked[bodyStart] === "{" ? jsonObjectEnd(masked.slice(bodyStart, fence.bodyEnd)) : -1;
        const after = brace > 0 ? endAfterJson(masked, bodyStart + brace, stream, parsed) : undefined;
        if (brace > 0 && !after && stream) { heldAt = fence.start; break; }
        const json = brace > 0 ? masked.slice(bodyStart, bodyStart + brace) : "";
        if (fence.withJson && after?.words) {
          // D4 with words after the JSON on the info line: the shape decides, as D1.
          if (!textFormIsBlock(fence.kind, json, true)) {
            cursor = fence.end;
            continue;
          }
          region = { start: fence.start, end: after.end, block: { kind: fence.kind, body: json } };
        } else {
          // D6: its JSON object ends before more text, and the block is unclosed, or closed by the fence of
          // a code block that opens after the JSON: one in the text between, or its closing line itself when,
          // read with the text after the JSON, that line opens a code block that pairs rightly (closed, with
          // something in it and no fence of its own kind: the model left the block open and wrote on).
          const tail = after ? masked.slice(after.end, fence.bodyEnd) : "";
          let cut = Boolean(after && tail.trim() && (open || /(?:^|[\r\n])[ \t]{0,3}(?:`{3,}|~{3,})/.test(tail)));
          if (!cut && after && tail.trim() && fence.closed) {
            const rest = masked.slice(after.end);
            const restParsed = parseReply(rest);
            parsedChars += rest.length;
            const closerLine = lineStart(masked, Math.max(fence.bodyEnd, lineEnd(masked, fence.bodyEnd - 1) + 1)) - after.end;
            const later = restParsed.ordinaryFences.find((item) => lineStart(rest, item.start) === closerLine);
            // Still open at the end of a stream: later lines decide.
            if (stream && later && !later.closed && later.end >= rest.length) { heldAt = fence.start; break; }
            cut = Boolean(later?.closed && !later.pairsWrongly);
          }
          if (cut) {
            region = { start: fence.start, end: after!.end, block: { kind: fence.kind, body: json } };
          } else if (open && brace > 0 && after) {
            // Never closed, but its JSON ends with nothing after it (a closing fence on the JSON's line, say).
            region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: json } };
          } else if (fence.closed) {
            region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: masked.slice(bodyStart, fence.bodyEnd).trimEnd() } };
          } else {
            region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: masked.slice(bodyStart, fence.end).trimEnd(), unterminated: true } };
          }
        }
      }
    } else if (textMatch) {
      const openerStart = textMatch.index;
      const kind = textMatch[1]!.toLowerCase();
      const afterOpener = openerStart + textMatch[0].length;
      const le = lineEnd(masked, afterOpener);
      const restLine = masked.slice(afterOpener, le);
      if (/^[ \t]*\{/.test(restLine)) {
        // D1: same-line JSON.
        const jsonStart = afterOpener + restLine.indexOf("{");
        const end = jsonObjectEnd(masked.slice(jsonStart));
        if (end < 0) {
          if (stream) { heldAt = openerStart; break; }
          // A JSON that never ends has no shape: a persona's is text (B4); another kind's runs to the end.
          if (kind === "persona") { cursor = afterOpener; continue; }
          region = { start: openerStart, end: masked.length, block: { kind, body: masked.slice(jsonStart).trimEnd(), unterminated: true } };
        } else {
          const after = endAfterJson(masked, jsonStart + end, stream, parsed);
          if (!after) { heldAt = openerStart; break; }
          const json = masked.slice(jsonStart, jsonStart + end);
          if (!textFormIsBlock(kind, json, after.words)) { cursor = afterOpener; continue; }
          region = { start: openerStart, end: after.end, block: { kind, body: json } };
        }
      } else if (!restLine.replace(/\r$/, "").trim()) {
        // D2: an opener at the end of a text line, its JSON on the next lines.
        if (le >= masked.length) {
          if (stream) { heldAt = openerStart; break; }
          region = { start: openerStart, end: le };
        } else {
          const nextEnd = lineEnd(masked, le + 1);
          if (stream && nextEnd >= masked.length) { heldAt = openerStart; break; }
          if (OPENER_LINE.test(masked.slice(le + 1, nextEnd))) {
            // D5: doubled across lines: this opener goes, and the next one is read.
            region = { start: openerStart, end: le };
          } else {
            NON_SPACE.lastIndex = le + 1;
            const bodyStart = NON_SPACE.exec(masked)?.index ?? masked.length;
            // Only empty lines after it so far: a stream waits for the next text to decide it.
            if (stream && bodyStart >= masked.length) { heldAt = openerStart; break; }
            if (masked[bodyStart] !== "{") { cursor = afterOpener; continue; }
            const end = jsonObjectEnd(masked.slice(bodyStart));
            if (end < 0) {
              if (stream) { heldAt = openerStart; break; }
              if (kind === "persona") { cursor = afterOpener; continue; }
              region = { start: openerStart, end: masked.length, block: { kind, body: masked.slice(bodyStart).trimEnd(), unterminated: true } };
            } else {
              const after = endAfterJson(masked, bodyStart + end, stream, parsed);
              if (!after) { heldAt = openerStart; break; }
              const json = masked.slice(bodyStart, bodyStart + end);
              if (!textFormIsBlock(kind, json, false)) { cursor = afterOpener; continue; }
              region = { start: openerStart, end: after.end, block: { kind, body: json } };
            }
          }
        }
      } else {
        cursor = afterOpener;
        continue;
      }
    }
    if (!region) break;
    if (reshapes >= RESHAPE_LIMIT) {
      // Past the limit: the reply is cut here (a stream holds here until it ends).
      heldAt = region.start;
      capped = "reshape";
      break;
    }
    if (options.readLimit && readReshapes >= READ_RESHAPES) {
      heldAt = region.start;
      capped = "read";
      break;
    }
    const cut = cleanCut(masked, region, parsed);
    // The break's line ending isn't known yet (a stream's first line): the stream waits for the line's end.
    if (!cut && stream) {
      heldAt = region.start;
      break;
    }
    // The stored reply's only line, with no line break anywhere: a line feed.
    const [cutStart, cutEndRaw, paragraphBreak, hardBreakAt] = cut ?? cleanCut(`${masked}\n`, region, parsed)!;
    const cutEnd = Math.min(cutEndRaw, masked.length);
    // A block cut with its lines at the very end, with no line break after it yet (one may still come).
    endsWithCut = cutEnd >= masked.length && cutStart === lineStart(masked, region.start) && cutStart > 0 && !/[\r\n]$/.test(masked.slice(cutStart, cutEnd));
    regions.push({ ...region, original: [toOriginal(cutStart), toOriginal(cutStart) + (cutEnd - cutStart)] });
    masked = `${masked.slice(0, cutStart)}${paragraphBreak}${masked.slice(cutEnd)}`;
    cuts.push({ at: cutStart, length: cutEnd - cutStart, inserted: paragraphBreak.length });
    cursor = cutStart;
    if (hardBreakAt !== undefined) {
      // In a list: the hard line break goes at the end of the line before (two spaces put in, nothing taken out).
      masked = `${masked.slice(0, hardBreakAt)}  ${masked.slice(hardBreakAt)}`;
      cuts.push({ at: hardBreakAt, length: 0, inserted: 2 });
      cursor += 2;
    }
    reshapes += 1;
    readReshapes += 1;
    stale = true;
  }
  if (stale) {
    parsed = parseReply(masked);
    parsedChars += masked.length;
  }
  const stoppedLine = heldAt >= 0 ? lineStart(masked, heldAt) : undefined;
  return {
    // Held: the text before the block it waits on, without openers or spaces at its end.
    text: heldAt >= 0 ? withoutBareMarker(trimEndOf(stripTrailingOpeners(masked.slice(0, heldAt)), " \t\uFEFF")).replace(/(?:\r\n|\r|\n)$/, "") : masked,
    blocks: regions.flatMap((region) => (region.block ? [region.block] : [])),
    spans: regions.map((region) => region.original),
    ...(heldAt >= 0 ? { held: true } : {}),
    ...(heldAt >= 0 && heldOpenFence ? { heldOpenFence: true } : {}),
    ...(capped ? { capped } : {}),
    ...(parsed.openOrdinaryFence && heldAt < 0 ? { openOrdinaryFence: true } : {}),
    // A read capped by its re-parses may still settle before the block that capped it.
    ...((stream && capped !== "reshape") || capped === "read" ? settle(masked, ...settledOrCappedLine(masked, parsed, heldAt, capped, stream), regions, options.reshapesBefore ?? 0, toOriginal) : {}),
    ...(stoppedLine !== undefined ? { stoppedLine: toOriginal(stoppedLine), textBeforeStop: masked.slice(0, stoppedLine) } : {}),
    ...(endsWithCut && heldAt < 0 ? { endsWithCut: true } : {}),
    parsedChars,
  };
}

/**
 * The cut for a block (#416 PM rulings): the block goes, and it leaves a paragraph break.
 * - A block that is its lines' whole text goes with its indent and the line break that ends it; text before or
 *   after it on its line stays (doubled openers just before it go too, D5, and the spaces before it).
 * - The break: where text comes before the block (on its line, or the line before), an empty line separates it
 *   from what follows, so the lines around the block don't run into one paragraph, a setext heading or a table.
 *   In a list (the block's line starts with a list marker or an indent), an empty line would make a tight list
 *   loose, so the line before ends with a hard line break (two spaces) instead. After an empty line, or at the
 *   start, nothing. Decided from those two lines alone, so every read decides alike.
 * Returns the cut's start and end and the text put in its place.
 */
/** Text before a held block without a bare list marker on its last line: the block may take it (cleanCut). */
function withoutBareMarker(text: string): string {
  const ls = lineStart(text, text.length);
  const line = text.slice(ls);
  return LIST_ITEM_LINE.test(line) && !line.replace(LIST_ITEM_LINE, "").trim() ? text.slice(0, ls) : text;
}

/** Columns of a line's indent (a tab to the next multiple of four). */
function indentWidthOf(line: string): number {
  let width = 0;
  for (const char of line) {
    if (char === " ") width += 1;
    else if (char === "\t") width += 4 - (width % 4);
    else break;
  }
  return width;
}

/** The column a list item's content starts at: its indent, its marker, and one to four spaces after it (one if more). */
function itemContentColumn(line: string): number {
  const match = /^([ \t]*)([-*+]|\d{1,9}[.)])([ \t]*)/.exec(line);
  if (!match) return 0;
  const before = indentWidthOf(match[1]!) + match[2]!.length;
  const spaces = indentWidthOf(`${" ".repeat(before)}${match[3]}`) - before;
  return before + (spaces >= 1 && spaces <= 4 ? spaces : 1);
}

/** A line's text after its indent and any list marker is paragraph text: not a fence, heading, quote, HTML line or rule. */
function paragraphText(line: string): boolean {
  const content = line.replace(LIST_ITEM_LINE, "").replace(/^[ \t]+/, "");
  return content !== "" && !/^(?:`{3,}|~{3,}|#|>|<)/.test(content) && !/^(?:[-*_][ \t]*){3,}$/.test(content);
}

/**
 * Whether a line is in a list, read from the lines themselves (#416 review S2-2), as CommonMark places it:
 * - it starts a list item (at any indent);
 * - it continues a paragraph that is in a list (no empty line between, the line above paragraph text in a
 *   list): a lazy or continuation line, whatever its indent; a fence, heading, quote or HTML line at the
 *   margin starts a block instead;
 * - otherwise (after an empty line, or a line that starts a block) it is in the item above it whose content
 *   column its indent reaches; an item line further in is a deeper one, and a margin line that starts no item
 *   ends the search. An indent short of the content column, after a paragraph, is the paragraph's (one to three
 *   spaces mean nothing there), and a hard break would join paragraphs or make a heading or a table.
 * Read from lines, not from a parse, so every read decides alike: a read starts at a margin line outside any
 * list, or at a top-level item's line, and the search never passes one. (Disclosed: a line after an item's
 * open code block can read as a continuation.)
 */
function lineInList(text: string, lineAt: number, line: string, code: Array<[number, number]> = [], memo?: Map<number, boolean>): boolean {
  const known = memo?.get(lineAt);
  if (known !== undefined) return known;
  const result = lineInListUncached(text, lineAt, line, code, memo);
  memo?.set(lineAt, result);
  return result;
}

function lineInListUncached(text: string, lineAt: number, line: string, code: Array<[number, number]>, memo?: Map<number, boolean>): boolean {
  if (LIST_ITEM_LINE.test(line)) return true;
  const indent = indentWidthOf(line);
  const blockStart = /^[ \t]*(?:`|~|#|>|<)/.test(line);
  if (indent === 0 && blockStart) return false;
  // `immediate`: the next line up with text is right above (no empty line between). `lowestAfterBlank`: the
  // least indent of a line passed that has an empty line above it: one short of an item's content column ends
  // that item's list there (it can't be a lazy line).
  let immediate = true;
  let below = indent;
  let lowestAfterBlank = Infinity;
  let at = lineAt;
  while (at > 0) {
    const previousStart = lineStart(text, at - 1);
    const previous = text.slice(previousStart, at).replace(/(?:\r\n|\r|\n)$/, "");
    at = previousStart;
    if (!previous.trim()) {
      immediate = false;
      lowestAfterBlank = Math.min(lowestAfterBlank, below);
      continue;
    }
    // A line of a code block (the parse knows them; a code block is never split by a read): a list marker in it
    // isn't one. A code block at the margin ended any list above it.
    const inCode = code.find(([from, to]) => previousStart + indentWidthOf(previous) >= from && previousStart < to);
    if (inCode) {
      if (indentWidthOf(text.slice(lineStart(text, inCode[0]), inCode[0] + 1)) === 0) return false;
      immediate = false;
      continue;
    }
    // Continuing the paragraph right above: in a list exactly when that line is.
    if (immediate && !blockStart && paragraphText(previous)) return lineInList(text, previousStart, previous, code, memo);
    immediate = false;
    if (indent === 0) return false;
    const previousIndent = indentWidthOf(previous);
    if (LIST_ITEM_LINE.test(previous)) {
      const column = itemContentColumn(previous);
      if (indent >= column) return lowestAfterBlank >= column;
      if (previousIndent === 0) return false;
      below = previousIndent;
      continue;
    }
    // A margin line that starts no item ends the search, unless it is a lazy line of an item (the item goes on).
    if (previousIndent === 0 && !(paragraphText(previous) && lineInList(text, previousStart, previous, code, memo))) return false;
    below = previousIndent;
  }
  return false;
}

/**
 * After a block in a list taken with its lines: whether the list goes on at the next line, so a hard line break
 * keeps it tight (#416 review S2-2). Not when the next line is at the margin and starts no item: the block ended
 * the list there, and after a hard break that line would join the item's text (a lazy line); and not when it
 * could underline a heading (`---`, `===`): after a hard break it would make the item's text one (P21). An
 * empty line keeps both as they were. With no next line yet, or an empty one, the list goes on: a stream decides
 * again when the line arrives (it shows the line after a cut only once it is complete).
 */
function listGoesOn(text: string, blockLineAt: number, nextAt: number, textAfter: boolean, code: Array<[number, number]>): boolean {
  if (textAfter || nextAt >= text.length) return true;
  const next = text.slice(nextAt, lineEnd(text, nextAt)).replace(/\r$/, "");
  if (!next.trim()) return true;
  if (/^[ \t]*(?:=+|-+)[ \t]*$/.test(next)) return false;
  // Read as if the block's lines were an empty line: the next line is in a list only as an item, or at an item's
  // content column (a paragraph line further left, after the block, isn't).
  return lineInList(`${text.slice(0, blockLineAt)}\n${text.slice(nextAt)}`, blockLineAt + 1, next, code);
}

/**
 * The paragraph break a cut leaves (PM rulings, round 6; the seam for the paragraph-break cut, #416): where the
 * block was, an empty line, or in a list a hard line break (two spaces) so a tight list stays tight. Text before
 * the block on its line keeps the break after it; a block that is its lines' whole text takes them and the
 * line break that ends them: none after an empty line, else an empty line, or a hard break when the block is in
 * a list. A bare list marker before the block goes with it (an empty item shows an empty bullet, or after a
 * paragraph turns it into a heading), and then the line before says whether the break is a list's; or the
 * marker stays before the text after the block on its line.
 */
function cleanCut(text: string, whole: Region, parsed: Parsed): [number, number, string, number?] | undefined {
  // A region that runs into the next line's start (a fence ended by its container) ends at its own line's end.
  let regionEnd = whole.end;
  while (regionEnd > whole.start && /[\r\n]/.test(text[regionEnd - 1]!)) regionEnd -= 1;
  const region = { start: whole.start, end: regionEnd };
  const ls = lineStart(text, region.start);
  const before = text.slice(ls, region.start);
  const kept = trimEndOf(stripTrailingOpeners(before), " \t\uFEFF");
  const le = lineEnd(text, region.end);
  const lineEndNoCr = text[le - 1] === "\r" ? le - 1 : le;
  // Text after it on its line: where it starts.
  NON_SPACE.lastIndex = region.end;
  const afterAt = NON_SPACE.exec(text)?.index ?? text.length;
  const textAfter = afterAt < lineEndNoCr;
  // A bare list marker before it ("- ```…"): the block is the item's first content, so the marker goes with a
  // block that is its line's whole text, and stays before text after it on its line (#416 review P15).
  const bareMarker = kept.trim() !== "" && LIST_ITEM_LINE.test(kept) && !kept.replace(LIST_ITEM_LINE, "").trim();
  // The reply's own line break (a CRLF reply gets CRLF): the one ending this line, the same in every read
  // whatever its bounds. A stream doesn't have it yet while the line is its last: "" asks it to wait for it
  // (the stored reply's last line, with none after it, gets a line feed).
  const known = /^(?:\r\n|\r|\n)/.exec(text.slice(lineEndNoCr))?.[0] ?? "";
  const nl = known || "\n";
  // A break whose line ending isn't known yet: undefined (a stream waits for the line's end).
  const put = (cut: [number, number, string, number?]): [number, number, string, number?] | undefined => (!known && cut[2].includes("\n") ? undefined : cut);
  if (bareMarker && textAfter) {
    // "- ```…{…} done": the item is "- done".
    return put([ls + kept.length, afterAt, " "]);
  }
  if (kept.trim() && !bareMarker) {
    // Text before it on its line: the break goes between that text and what follows (paragraphBreak).
    const keptEnd = ls + kept.length;
    if (!inRanges(parsed.htmlRanges, region.start) && lineInList(text, ls, text.slice(ls, region.start), parsed.codeRanges)) return put([keptEnd, textAfter ? afterAt : lineEndNoCr, textAfter ? `  ${nl}` : "  "]);
    return put([keptEnd, textAfter ? afterAt : lineEndNoCr, textAfter ? `${nl}${nl}` : nl]);
  }
  // From its line's start (a bare marker too): the line before decides the break.
  const breakLength = le >= text.length ? 0 : text[le] === "\r" && text[le + 1] === "\n" ? 2 : 1;
  const end = textAfter ? afterAt : le + breakLength;
  if (ls > 0) {
    const previousStart = lineStart(text, ls - 1);
    const previousLine = text.slice(previousStart, ls).replace(/(?:\r\n|\r|\n)$/, "");
    if (!previousLine.trim()) return put([ls, end, ""]);
    // In a list, a hard line break: the block's own line decides, or for a bare-marker item that goes whole, the
    // line before (with its only item gone, a list after a paragraph is gone too, P15).
    // (A line in an HTML block is literal text: in no list.)
    if (!inRanges(parsed.htmlRanges, bareMarker ? previousStart : region.start) && (bareMarker ? lineInList(text, previousStart, previousLine, parsed.codeRanges) : lineInList(text, ls, text.slice(ls, region.start + 1), parsed.codeRanges)) && listGoesOn(text, ls, end, textAfter, parsed.codeRanges)) {
      // A hard line break at the end of the line before (unless it has one): the list stays tight.
      if (/ {2}$/.test(previousLine)) return [ls, end, ""];
      // The cut takes the block's lines; the caller puts two spaces at the line before's end.
      return [ls, end, "", previousStart + previousLine.length];
    }
    // After a line of text, an empty line.
    return put([ls, end, nl]);
  }
  return put([ls, end, ""]);
}

const NON_SPACE = /\S/g;

/**
 * Where a read may freeze the text it has read (#416 review: a stream reads only the lines after it; the
 * stored reply is read a window at a time). `at` is a line start: the text before it reads the same
 * whatever follows (`text` is how it reads, with its blocks taken out, and `reshapes` counts its regions
 * that changed what followed them), and the text from `at` on reads the same parsed on its own. The same
 * lines are settled whatever the read's bounds, so a stream and the stored reply freeze at the same places.
 */
export type Settle = { at: number; text: string; blocks: ProposalBlock[]; spans: Array<[number, number]>; reshapes: number };

/**
 * A line that, after a line with text, reads the same on its own (#416 review): one starting with a
 * letter, digits that aren't a list marker, or a character that starts no block (`|`, `(`, quotes), or
 * one whose block starts after a paragraph too (an ATX heading's `#`, a fence's backticks or tildes). A line that only continues a
 * paragraph when one is open (`<tag>`, `2.`, `===`, `[a]:`, an indent) isn't.
 */
const SETTLED_AFTER_TEXT = /^(?:\p{L}|\d+(?![\d.)])|[|("'#`~])/u;

/**
 * The last settled line of the text as read (see `Settle`), judged on the text with its blocks cut out.
 * Held (a block still undecided, or the read stopped at a block): only lines before the held block's line,
 * which its cut will change.
 */
function settledLine(masked: string, parsed: Parsed, heldAt: number): number {
  const limit = heldAt >= 0 ? lineStart(masked, heldAt) : masked.length + 1;
  // A margin line the cut's list reading (lineInList) puts in a list is never settled: that reading searches
  // back past such lines, and a read that started at one couldn't see what it found there.
  const memo = new Map<number, boolean>();
  let best = 0;
  let previousBlank = true;
  let start = 0;
  while (start < limit && start <= masked.length) {
    const end = lineEnd(masked, start);
    const line = masked.slice(start, end);
    if (
      start > 0 &&
      // At the margin, and either after an empty line or a line no earlier line can turn into something else.
      // (Not a byte-order mark: one at the start of the text read on its own would be dropped, C3.)
      // Or a top-level list item's first line: the items before it read the same without it, and it
      // starts a list read on its own as it starts an item.
      (parsed.topItemStarts.has(start) ||
        ((previousBlank ? /^[^ \t\r\n\uFEFF]/.test(line) : SETTLED_AFTER_TEXT.test(line)) && !inRanges(parsed.containerRanges, start) && !lineInList(masked, start, line, parsed.codeRanges, memo)))
    ) {
      best = start;
    }
    previousBlank = !line.trim();
    if (end >= masked.length) break;
    start = end + 1;
  }
  return best;
}

/**
 * Where a read settles: its settled line (settledLine), or, for a read stopped by its re-parse limit at a block
 * that starts its own line at the margin, after an empty line or at the start of what this read has left,
 * inside no container, that block's line. Its cut leaves the lines before it as they are (cleanCut takes only
 * its own lines), so the next read can start there (#416 review: five or more blocks in a row, each on its own
 * lines, had nowhere to settle and were read fail safe). The second value says the block's line was taken: it
 * may be the start of what is left (every line before it in this read was cut), which settles past those cuts.
 */
function settledOrCappedLine(masked: string, parsed: Parsed, heldAt: number, capped: Classified["capped"], more: boolean): [number, boolean] {
  const line = settledLine(masked, parsed, heldAt);
  if (capped !== "read" || heldAt < 0 || lineStart(masked, heldAt) !== heldAt) return [line, false];
  if (!/^[^ \t\r\n\uFEFF]/.test(masked.slice(heldAt, heldAt + 1))) return [line, false];
  // Its own fence starts there: only a container that starts before it counts.
  if (parsed.containerRanges.some(([from, to]) => from < heldAt && heldAt < to)) return [line, false];
  if (heldAt > 0 && masked.slice(lineStart(masked, heldAt - 1), heldAt).trim()) return [line, false];
  // After a list, quote or code block above: what follows the block, with it gone, could join that list (an
  // item takes an indented line after it; #416 fuzz). So it settles there only when the block is a closed fence
  // and the first line with text after it starts at the margin (round 9: five or more blocks in a row after a
  // list read fail safe; main records them). Nothing above in this read: everything before it was cut, and the
  // line it started on was checked when it settled.
  for (let at = lineStart(masked, Math.max(0, heldAt - 1)); heldAt > 0; at = lineStart(masked, at - 1)) {
    const above = masked.slice(at, lineEnd(masked, at));
    if (above.trim()) {
      if ((/^[ \t]/.test(above) || inRanges(parsed.containerRanges, at)) && !marginAfterClosedFence(masked, parsed, heldAt, more)) return [line, false];
      break;
    }
    if (at === 0) break;
  }
  return heldAt >= line ? [heldAt, true] : [line, false];
}

/**
 * Whether the block at `heldAt` is a closed fence followed, at its first line with text, by a line at the margin,
 * which no list above can take as its own (round 9). Text still to come (`more`) with nothing after the fence
 * yet: not known, so no.
 */
function marginAfterClosedFence(masked: string, parsed: Parsed, heldAt: number, more: boolean): boolean {
  const own = parsed.fences.find((fence) => fence.start === heldAt);
  if (!own || !own.closed) return false;
  NON_SPACE.lastIndex = own.end;
  const next = NON_SPACE.exec(masked)?.index;
  if (next === undefined) return !more;
  return next === lineStart(masked, next);
}

function settle(masked: string, best: number, atBlock: boolean, regions: Array<Region & { original: [number, number] }>, reshapesBefore: number, toOriginal: (at: number) => number): { settle?: Settle } {
  if (!best && !atBlock) return {};
  // The regions cut before the settled line (at a block at the start of what is left: past the cuts there).
  const original = toOriginal(best);
  if (original <= 0) return {};
  const before = regions.filter((region) => region.original[0] < original);
  return {
    settle: {
      at: original,
      text: masked.slice(0, best),
      blocks: before.flatMap((region) => (region.block ? [region.block] : [])),
      spans: before.map((region) => region.original),
      reshapes: reshapesBefore + before.length,
    },
  };
}

