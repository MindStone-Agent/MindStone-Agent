import { parse, postprocess, preprocess } from "micromark";
import { hasPersonaProposalShape } from "../persona/create.js";

/**
 * Proposal blocks in a reply (#416), classified by where a CommonMark parser (micromark) puts them, so
 * what is taken out of the reply is decided the way the reply is displayed (PM ruling: what CommonMark
 * displays is the single source of truth).
 *
 * - A fenced code block whose info names a proposal kind (`mindstone-<kind>-proposal`, any case, after
 *   an optional language word) is a block when it sits at the top level or in a list item.
 * - In a blockquote (on a line with its own `>`), in an indented code block or in another fenced block it
 *   is an example: left exactly as written, never proposed. An HTML block is shown as literal text by the
 *   Console and the connectors, so it is read as text (PM ruling).
 *
 * Where the reply departs from CommonMark, a model's proposal is still read (each is said where it is
 * applied below):
 * - D1, same-line text: `text ```mindstone-persona-proposal {...}` in text is a paragraph to the parser.
 *   A persona's is a block when its JSON has a persona proposal's shape (name and persona text, PM
 *   ruling), with or without words after it, which stay text; without the shape it is text, no note.
 * - D2, an opener at the end of a text line with the JSON on the next lines (the shape decides, as D1).
 * - D3, a bare fence whose first line is the kind (`````\nmindstone-persona-proposal`).
 * - D4, JSON on a fence's own info line (````mindstone-persona-proposal {...}`); with words after the
 *   JSON on that line, the shape decides, as D1.
 * - D5, doubled openers: an opener just before another is part of it.
 * - D6, a block whose JSON object ends before more text ends there, and that text is read as Markdown
 *   again: when it never closes (CommonMark runs it to the end of its container), and when the fence that
 *   closed it belongs to a code block that opens in that text.
 * - D7, a fence-only line right after a D1, D2 or D6 block's JSON is that block's closing fence: always
 *   when it is the opener's own fence run, and otherwise unless the code block it would open is closed
 *   and wraps a proposal's example (see `wrapsExample`).
 * - D8, an opener on a lazy line of a blockquote (a line with no `>` of its own, which the parser keeps
 *   in the quote) is read at the quote's parent level.
 *
 * Cost (#416 review): a reply is read a piece at a time, cut at settled lines (`Settle`): the stored reply
 * a window at a time, a stream the lines after the last settled one (ReplyStreamFilter). A piece is parsed
 * again only after a region changes what follows it. Limits, with what happens past them:
 * RESHAPE_LIMIT and STREAM_UNSETTLED_LIMIT.
 */

const PROPOSAL_KINDS = "memory|calendar|persona|skill|network";
/** The kind's name after a fence run: an optional space (SP1) and an optional language word before it. */
const NAME = `[ \\t]*(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-`;
const KIND_INFO = new RegExp(`^(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal$`, "i");
const KIND_INFO_WITH_JSON = new RegExp(`^(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal[ \\t]*\\{`, "i");
/** A proposal opener in text, not right after another backtick or tilde. */
const TEXT_OPENER = new RegExp(`(?<![\`~])(?:\`{3,}|~{3,})${NAME}(${PROPOSAL_KINDS})-proposal(?![A-Za-z0-9_-])`, "gi");
/** A proposal opener anywhere, its fence run captured: for "does this code block wrap an example" (D7). */
const ANY_OPENER = new RegExp(`(\`{3,}|~{3,})${NAME}(?:${PROPOSAL_KINDS})-proposal`, "gi");
/** A line that opens a proposal fence (optionally with its JSON after it): the second of a doubled opener. */
const OPENER_LINE = new RegExp(`^[ \\t]*(?:\`{3,}|~{3,})${NAME}(${PROPOSAL_KINDS})-proposal(?:[ \\t]*\\{.*|[ \\t]*)\\r?$`, "i");
/** Openers at the end of a line's text (D5). */
const TRAILING_OPENER = new RegExp(`[ \\t]*(?:\`{3,}|~{3,})${NAME}(?:${PROPOSAL_KINDS})-proposal[ \\t]*$`, "i");
/** Fence runs (and the spaces between them) at the start of a line's rest. */
const LEADING_FENCE_RUNS = /^[ \t]*(?:(?:`{3,}|~{3,})[ \t]*)*/;
/** A line that is only a fence run, at any indent (D7). */
const FENCE_ONLY_LINE = /^[ \t]*(?:`{3,}|~{3,})[ \t]*\r?$/;
/** A line with its own blockquote marker: an opener on it is quoted (an example); on a lazy line it isn't (D8). */
const QUOTED_LINE = /^[ \t]{0,3}>/;
/**
 * Blocks that change what follows them (so the reply is parsed again after each), at most, per reply
 * (#416 review: no reply can make the parser run without end). The reply is cut at the block that
 * would pass it: the stored reply is the text before it and RESHAPE_LIMIT_NOTE, and a stream holds from
 * there, so what was shown is the start of the stored reply.
 */
export const RESHAPE_LIMIT = 16;
export const RESHAPE_LIMIT_NOTE = "(The rest of this reply isn't shown: it has more proposal blocks than one reply can carry.)";
/** The same, per read of a stream's unsettled lines (each new line reads them again): past it the stream holds until the reply ends. */
const STREAM_READ_RESHAPES = 4;
/**
 * Unsettled text a stream reads again on each new line, at most (#416 review: about 2 ms of parsing a
 * line). Past this (a long list or quote with no settled line in it) the stream holds until the reply
 * ends, and the stored reply is shown then.
 */
export const STREAM_UNSETTLED_LIMIT = 8_000;

export type ProposalBlock = { kind: string; body: string; unterminated?: boolean };

type Region = { start: number; end: number; block?: ProposalBlock; reshapes?: boolean };

type Parsed = {
  /** Real proposal fences: [start, end), the kind, where the body is, and whether a closing fence ended it. */
  fences: Array<{ start: number; end: number; kind: string; bodyStart: number; bodyEnd: number; closed: boolean; withJson: boolean }>;
  /** Code the parser shows as code (indented blocks, fences that aren't proposals): examples. */
  codeRanges: Array<[number, number]>;
  /** Blockquotes: an opener on a line with its own `>` is an example (D8 for the rest). */
  quoteRanges: Array<[number, number]>;
  /** Containers a stream can't settle inside: quotes, lists, code, HTML blocks, real fences. */
  containerRanges: Array<[number, number]>;
  /** An ordinary fence still open at the end of the text, at the top level: the stream's line being written is its content. */
  openOrdinaryFence: boolean;
  /** Where a top-level list item starts, at the margin: a stream can settle there (see `settle`). */
  topItemStarts: Set<number>;
  /** That fence: where it starts and where its content starts (a stream can settle inside it, see `settle`). */
  openFence?: { start: number; contentStart: number };
  /** Fences that aren't proposals: where they start, whether a closing fence ended them, and whether they wrap a proposal's example (D7). */
  ordinaryFences: Array<{ start: number; end: number; closed: boolean; wrapsExample: boolean }>;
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
  let out = text;
  while (TRAILING_OPENER.test(out)) out = out.replace(TRAILING_OPENER, "");
  return out;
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

/** The parse of `text`: real proposal fences, examples, and the containers a stream can't settle in. */
function parseReply(text: string): Parsed {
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
  let quoteDepth = 0;
  let listDepth = 0;
  let openOrdinaryFence = false;
  let openFence: Parsed["openFence"];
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
      if (kind === "enter") containerRanges.push([start, end]);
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
      ordinaryFences.push({ start, end, closed, wrapsExample: wrapsExample(source.slice(start, openerEnd), source.slice(contentStart, closeStart)) });
      // Open at the end and at the top level: the line being written is its content or its closing fence.
      // (In a quote or a list, a line can end the container, and the fence with it.)
      if (!closed && end >= textEnd && quoteDepth === 0 && listDepth === 0) {
        openOrdinaryFence = true;
        openFence = { start, contentStart };
      }
      // A bare fence with nothing in it yet may still name its kind on the next line (D3).
      if (!closed && !info.trim() && contentStart >= textEnd) fences.push({ start, end, kind: "", bodyStart: end, bodyEnd: end, closed, withJson: false });
    }
  }
  return { fences, codeRanges, quoteRanges, containerRanges, openOrdinaryFence, ordinaryFences, topItemStarts, ...(openFence ? { openFence } : {}) };
}

/**
 * A code block wraps a proposal's example (D7) when it holds an opener its own fence can't be closed by:
 * a fence of the other character, or a shorter one (````` ```` ````` around ```` ``` ````). One that a
 * fence like the opener's would close (```` ``` ```` before ```` ```mindstone-… ````) doesn't: the inner
 * block's closing fence closes it, so it is not a wrapper but a block's closing fence pairing with a later one.
 */
function wrapsExample(openerLine: string, content: string): boolean {
  const run = /(`{3,}|~{3,})/.exec(openerLine)?.[1] ?? "";
  ANY_OPENER.lastIndex = 0;
  for (let match = ANY_OPENER.exec(content); match; match = ANY_OPENER.exec(content)) {
    const inner = match[1]!;
    if (inner[0] !== run[0] || inner.length < run.length) return true;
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
function endAfterJson(text: string, jsonEnd: number, stream: boolean, parsed: Parsed, openerRun: string): { end: number; words: boolean; tookFence: boolean } | undefined {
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
  // D7: the block's closing fence. The same run as the block's opener always is. Another (longer, or the
  // other character) isn't when the code block CommonMark opens there is closed and wraps a proposal's
  // example (it keeps its own fence); still open at the end of a stream, later lines decide.
  const sameRun = /(`{3,}|~{3,})/.exec(text.slice(le + 1, next))?.[1] === openerRun;
  const opened = sameRun ? undefined : parsed.ordinaryFences.find((fence) => lineStart(text, fence.start) === le + 1);
  if (opened && stream && !opened.closed && opened.end >= text.length) return undefined;
  if (opened?.closed && opened.wrapsExample) return { end: beforeBreak(le), words: false, tookFence: false };
  return { end: beforeBreak(next), words: false, tookFence: true };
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
  /** Stop at STREAM_READ_RESHAPES re-parses in this read (a stream reads its unsettled lines on every line). */
  readLimit?: boolean;
  reshapesBefore?: number;
  settleFrom?: number;
};

type Classified = {
  text: string;
  blocks: ProposalBlock[];
  held?: boolean;
  /** Stopped at a limit: RESHAPE_LIMIT for the whole reply, or this read's STREAM_READ_RESHAPES. */
  capped?: "reshape" | "read";
  openOrdinaryFence?: boolean;
  settle?: Settle;
};

/**
 * The reply split into its text and its proposal blocks (#416).
 *
 * Read in pieces that end at settled lines (see `Settle`): a final read takes the reply a window at a
 * time, and a stream (`stream`, with `reshapesBefore` and `settleFrom` from `ReplyStreamFilter`) reads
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
  options: { stream?: boolean; reshapesBefore?: number; settleFrom?: number } = {},
): Classified & { cut?: boolean } {
  if (options.stream) return classify(replyText, { hold: true, readLimit: true, reshapesBefore: options.reshapesBefore, settleFrom: options.settleFrom });
  let at = 0;
  let lead = "";
  let frozen = "";
  let reshapes = 0;
  const blocks: ProposalBlock[] = [];
  let size = FINAL_WINDOW;
  for (;;) {
    const rest = replyText.slice(at);
    if (rest.length <= size) {
      const read = classify(`${lead}${rest}`, { reshapesBefore: reshapes, settleFrom: lead.length });
      const text = `${frozen}${read.text.slice(lead.length)}`;
      blocks.push(...read.blocks);
      if (read.capped === "reshape") return { text: `${text.trimEnd()}\n\n${RESHAPE_LIMIT_NOTE}`, blocks, cut: true };
      return { text, blocks, ...(read.openOrdinaryFence ? { openOrdinaryFence: true } : {}) };
    }
    // The window's complete lines, as a stream would have them (before the whole line break).
    let end = lineEnd(rest, size);
    if (end >= rest.length) { size = rest.length; continue; }
    if (rest[end] === "\n" && rest[end - 1] === "\r") end -= 1;
    const read = classify(`${lead}${rest.slice(0, end)}`, { hold: true, reshapesBefore: reshapes, settleFrom: lead.length });
    if (read.capped === "reshape") {
      blocks.push(...read.blocks);
      return { text: `${`${frozen}${read.text.slice(lead.length)}`.trimEnd()}\n\n${RESHAPE_LIMIT_NOTE}`, blocks, cut: true };
    }
    if (!read.settle) {
      // No settled line in it (a long quote, say): a larger window.
      size *= 2;
      continue;
    }
    frozen += read.settle.text.slice(lead.length);
    blocks.push(...read.settle.blocks);
    at += read.settle.at - lead.length;
    reshapes = read.settle.reshapes;
    lead = read.settle.lead;
    size = FINAL_WINDOW;
  }
}

/** The text a final read classifies at a time (more when it has no settled line). */
const FINAL_WINDOW = 4_096;

function classify(replyText: string, options: ClassifyOptions): Classified {
  const stream = options.hold === true;
  let masked = replyText;
  const regions: Region[] = [];
  let cursor = 0;
  let heldAt = -1;
  let capped: Classified["capped"];
  let readReshapes = 0;
  let parsed = parseReply(masked);
  let reshapes = options.reshapesBefore ?? 0;
  // Each pass handles the first candidate at or after `cursor`. A region is taken out of the text the
  // parser reads (spaces, and a line break where text follows on its last line); the text is parsed again
  // only when the region changes what follows it.
  for (let guard = 0; guard < 100_000; guard += 1) {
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
    // A fence region changes what follows it when it ends before the fence does (D4 with words, D6). A
    // text-form one does unless it leaves text before it on its line and none after (see below).
    let fenceReshapes = false;
    let textForm = false;
    if (fence && (!textMatch || fence.start <= textMatch.index)) {
      if (!fence.kind) {
        // A bare fence at the end with nothing in it yet (D3): only the next line decides.
        if (stream) { heldAt = fence.start; break; }
        cursor = fence.end;
        continue;
      }
      const bodyStart = bodyOffset(masked, fence.bodyStart, fence.bodyEnd);
      const open = !fence.closed;
      if (stream && open && fence.end >= masked.length) { heldAt = fence.start; break; }
      const brace = masked[bodyStart] === "{" ? jsonObjectEnd(masked.slice(bodyStart, fence.bodyEnd)) : -1;
      const fenceRun = /(`{3,}|~{3,})/.exec(masked.slice(fence.start, lineEnd(masked, fence.start)))?.[1] ?? "";
      const after = brace > 0 ? endAfterJson(masked, bodyStart + brace, stream, parsed, fenceRun) : undefined;
      if (brace > 0 && !after && stream) { heldAt = fence.start; break; }
      const json = brace > 0 ? replyText.slice(bodyStart, bodyStart + brace) : "";
      if (fence.withJson && after?.words) {
        // D4 with words after the JSON on the info line: the shape decides, as D1.
        if (!textFormIsBlock(fence.kind, json, true)) {
          cursor = fence.end;
          continue;
        }
        region = { start: fence.start, end: after.end, block: { kind: fence.kind, body: json } };
        fenceReshapes = true;
      } else {
        // D6: its JSON object ends before more text, and the block is unclosed, or closed by the fence of
        // a code block that opens after the JSON.
        const tail = after ? masked.slice(after.end, fence.bodyEnd) : "";
        const cut = Boolean(after && tail.trim() && (open || /(?:^|\n)[ \t]{0,3}(?:`{3,}|~{3,})/.test(tail)));
        if (cut) {
          region = { start: fence.start, end: after!.end, block: { kind: fence.kind, body: json } };
          fenceReshapes = true;
        } else if (open && brace > 0 && after) {
          // Never closed, but its JSON ends with nothing after it (a closing fence on the JSON's line, say).
          region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: json } };
        } else if (fence.closed) {
          region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: replyText.slice(bodyStart, fence.bodyEnd).trimEnd() } };
        } else {
          region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: replyText.slice(bodyStart, fence.end).trimEnd(), unterminated: true } };
        }
      }
    } else if (textMatch) {
      textForm = true;
      const openerStart = textMatch.index;
      const kind = textMatch[1]!.toLowerCase();
      const afterOpener = openerStart + textMatch[0].length;
      const openerRun = /^(`{3,}|~{3,})/.exec(textMatch[0])![1]!;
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
          region = { start: openerStart, end: masked.length, block: { kind, body: replyText.slice(jsonStart).trimEnd(), unterminated: true } };
        } else {
          const after = endAfterJson(masked, jsonStart + end, stream, parsed, openerRun);
          if (!after) { heldAt = openerStart; break; }
          const json = replyText.slice(jsonStart, jsonStart + end);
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
              region = { start: openerStart, end: masked.length, block: { kind, body: replyText.slice(bodyStart).trimEnd(), unterminated: true } };
            } else {
              const after = endAfterJson(masked, bodyStart + end, stream, parsed, openerRun);
              if (!after) { heldAt = openerStart; break; }
              const json = replyText.slice(bodyStart, bodyStart + end);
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
    if (textForm) {
      // Text before it on its line and none after, within the line: the line stays a paragraph line and
      // nothing after it reads differently. Anything else (a line left empty, text moved to a line of its
      // own, a fence line taken) can.
      const ls = lineStart(masked, region.start);
      const le = lineEnd(masked, region.start);
      const textBefore = masked.slice(ls, region.start).trim() !== "";
      const textAfter = masked.slice(region.end, lineEnd(masked, region.end)).trim() !== "";
      region.reshapes = !(region.end <= le && textBefore && !textAfter);
    } else region.reshapes = fenceReshapes;
    if (region.reshapes && reshapes >= RESHAPE_LIMIT) {
      // Past the limit: the reply is cut here (a stream holds here until it ends).
      heldAt = region.start;
      capped = "reshape";
      break;
    }
    if (region.reshapes && options.readLimit && readReshapes >= STREAM_READ_RESHAPES) {
      heldAt = region.start;
      capped = "read";
      break;
    }
    regions.push(region);
    cursor = region.end;
    masked = maskRegion(masked, region);
    if (region.reshapes) {
      reshapes += 1;
      readReshapes += 1;
      parsed = parseReply(masked);
    }
  }
  return {
    text: render(replyText, regions, heldAt).text,
    blocks: regions.flatMap((region) => (region.block ? [region.block] : [])),
    ...(heldAt >= 0 ? { held: true } : {}),
    ...(capped ? { capped } : {}),
    ...(parsed.openOrdinaryFence && heldAt < 0 ? { openOrdinaryFence: true } : {}),
    ...(stream && !capped ? settle(replyText, masked, parsed, regions, heldAt, options.reshapesBefore ?? 0, options.settleFrom ?? 0) : {}),
  };
}

const NON_SPACE = /\S/g;

/**
 * Where a stream may freeze the text it has read (#416 review: a stream reads only the lines after it).
 * `at` is a line start: the text before it reads the same whatever follows (`text` is how it reads, with
 * its blocks taken out, and `reshapes` counts its regions that changed what followed them), and the text
 * from `at` on reads the same parsed on its own, after `lead` when there is one: the opening lines of an
 * ordinary fence the stream is inside.
 */
export type Settle = { at: number; text: string; blocks: ProposalBlock[]; reshapes: number; lead: string };

/**
 * A line that, after a line with text, reads the same on its own (#416 review): one starting with a
 * letter, digits that aren't a list marker, or a character that starts no block (`|`, `(`, quotes), or
 * an ATX heading's `#` (which starts a heading after a paragraph too). A line that only continues a
 * paragraph when one is open (`<tag>`, `2.`, `===`, `[a]:`, an indent) isn't.
 */
const SETTLED_AFTER_TEXT = /^(?:\p{L}|\d+(?![\d.)])|[|("'#])/u;

function settle(replyText: string, masked: string, parsed: Parsed, regions: Region[], heldAt: number, reshapesBefore: number, settleFrom: number): { settle?: Settle } {
  const limit = heldAt >= 0 ? heldAt : masked.length;
  let best = 0;
  let previousBlank = true;
  let start = 0;
  LINE_BREAK.lastIndex = 0;
  for (;;) {
    const match = LINE_BREAK.exec(masked);
    const end = match ? match.index : masked.length;
    const line = masked.slice(start, end);
    if (
      start > settleFrom &&
      start <= limit &&
      // At the margin, and either after an empty line or a line no earlier line can turn into something else.
      // (Not a byte-order mark: one at the start of the text read on its own would be dropped, C3.)
      // Or a top-level list item's first line: the items before it read the same without it, and it
      // starts a list read on its own as it starts an item.
      (parsed.topItemStarts.has(start) ||
        ((previousBlank ? /^[^ \t\r\n\uFEFF]/.test(line) : SETTLED_AFTER_TEXT.test(line)) && !inRanges(parsed.containerRanges, start))) &&
      // Not inside a region, and not after a block later lines could still change (held, see heldAt).
      !regions.some((region) => region.start < start && start <= region.end)
    ) {
      best = start;
    }
    previousBlank = !line.trim();
    if (!match) break;
    start = match.index + 1;
  }
  let lead = "";
  if (!best && heldAt < 0 && parsed.openFence) {
    // Inside an ordinary fence still open at the end, at the top level: its lines are its content. The
    // stream keeps its opening line and first content line (so it is read the same, D3 included) and
    // freezes the rest up to the last line.
    const fenceLine = lineStart(masked, parsed.openFence.start);
    const firstEnd = lineEnd(masked, parsed.openFence.contentStart);
    const last = lineStart(masked, masked.length);
    if (parsed.openFence.contentStart < masked.length && firstEnd < masked.length && last > firstEnd && last > settleFrom) {
      best = last;
      lead = replyText.slice(fenceLine, firstEnd + 1);
    }
  }
  if (!best) return {};
  const before = regions.filter((region) => region.end < best);
  return {
    settle: {
      at: best,
      text: render(replyText.slice(0, best), before, -1).text,
      blocks: before.flatMap((region) => (region.block ? [region.block] : [])),
      reshapes: reshapesBefore + before.filter((region) => region.reshapes).length,
      lead,
    },
  };
}

/** The text the parser reads with a region taken out: spaces, and a line break before text after it on its last line. */
function maskRegion(text: string, region: Region): string {
  // Line breaks stay as written (a carriage return on its own is one, as CommonMark reads it).
  const inner = text.slice(region.start, region.end).replace(/[^\r\n]/g, " ");
  const textAfter = text.slice(region.end, lineEnd(text, region.end)).trim().length > 0;
  const replaced = textAfter && inner.length > 0 && !/[\r\n]$/.test(inner) ? `${inner.slice(0, -1)}\n` : inner;
  return `${text.slice(0, region.start)}${replaced}${text.slice(region.end)}`;
}

/**
 * The reply's text with its regions taken out, as before: the text before a region on its line stays a
 * line (trailing openers off, D5), a block leaves an empty line, and text after it on its last line
 * starts the next line. A region with no block (a dropped doubled opener) leaves nothing.
 */
function render(text: string, regions: Region[], heldAt: number): { text: string } {
  let out = "";
  let at = 0;
  const cut = (region: Region, held: boolean) => {
    const ls = lineStart(text, region.start);
    if (ls < at) {
      // Starts on the line the previous region ended on: its text before it is that line's rest.
      out += text.slice(at, region.start).replace(/[ \t]+$/, "");
    } else {
      out += text.slice(at, ls);
      const before = stripTrailingOpeners(text.slice(ls, region.start)).replace(/[ \t\uFEFF]+$/, "");
      if (region.block || held) out += before ? `${before}\n` : "";
      else out += before;
    }
    if (held) return;
    if (region.block) out += "";
    const le = lineEnd(text, region.end);
    // The rest of its last line: its text, and a CRLF's CR kept as written (the stream's complete lines end
    // before the CR and put the break back whole, so both read the same).
    const rest = text.slice(region.end, le);
    const cr = rest.endsWith("\r") ? "\r" : "";
    const after = rest.slice(0, rest.length - cr.length).replace(/^[ \t]+/, "");
    if (region.block && after.trim()) out += `\n${after}`;
    else if (!region.block && after) out += ` ${after}`;
    out += cr;
    at = le;
  };
  for (const region of regions) cut(region, false);
  if (heldAt >= 0) {
    cut({ start: heldAt, end: heldAt }, true);
    return { text: out.replace(/\n$/, "") };
  }
  out += text.slice(at);
  return { text: out };
}
