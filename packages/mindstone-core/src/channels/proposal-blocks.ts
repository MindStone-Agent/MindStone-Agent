import { parse, postprocess, preprocess } from "micromark";
import { hasPersonaProposalShape } from "../persona/create.js";

/**
 * Proposal blocks in a reply (#416), classified by where a CommonMark parser (micromark) puts them, so
 * what is taken out of the reply is decided the way the reply is rendered.
 *
 * - A fenced code block whose info names a proposal kind (`mindstone-<kind>-proposal`, any case, after
 *   an optional language word) is a block when it sits at the top level or in a list item.
 * - In a blockquote, in an indented code block, in another fenced block or in an HTML block it is an
 *   example: left exactly as written, never proposed.
 *
 * Where the reply departs from CommonMark, a model's proposal is still read (each is said where it is
 * applied below):
 * - D1, same-line text: `text ```mindstone-persona-proposal {...}` in text is a paragraph to the parser.
 *   With nothing after the JSON on its line it is a block (the ticket's shape). With words after it, it
 *   is a block only when the JSON has a persona proposal's shape (PM ruling); otherwise it is text.
 * - D2, an opener at the end of a text line with the JSON on the next lines.
 * - D3, a bare fence whose first line is the kind (`````\nmindstone-persona-proposal`).
 * - D4, JSON on a fence's own info line (````mindstone-persona-proposal {...}`).
 * - D5, doubled openers: an opener just before another is part of it.
 * - D6, a block whose JSON object ends before more text ends there, and that text is read as Markdown
 *   again: when it never closes (CommonMark runs it to the end of its container), and when the fence that
 *   closed it belongs to a code block that opens in that text.
 * - D7, a fence-only line right after a block ending at its JSON (a closing fence the model wrote at an
 *   indent CommonMark doesn't accept) belongs to the block.
 */

const PROPOSAL_KINDS = "memory|calendar|persona|skill|network";
const KIND_INFO = new RegExp(`^(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal$`, "i");
const KIND_INFO_WITH_JSON = new RegExp(`^(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal[ \\t]*\\{`, "i");
/** A proposal opener in text, not right after another backtick or tilde. */
const TEXT_OPENER = new RegExp(`(?<![\`~])(?:\`{3,}|~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal(?![A-Za-z0-9_-])`, "gi");
/** A line that opens a proposal fence (optionally with its JSON after it): the second of a doubled opener. */
const OPENER_LINE = new RegExp(`^[ \\t]*(?:\`{3,}|~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal(?:[ \\t]*\\{.*|[ \\t]*)\\r?$`, "i");
/** Openers at the end of a line's text (D5). */
const TRAILING_OPENER = new RegExp(`[ \\t]*(?:\`{3,}|~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(?:${PROPOSAL_KINDS})-proposal[ \\t]*$`, "i");
/** Fence runs (and the spaces between them) at the start of a line's rest. */
const LEADING_FENCE_RUNS = /^[ \t]*(?:(?:`{3,}|~{3,})[ \t]*)*/;
/** A line that is only a fence run, at any indent (D7). */
const FENCE_ONLY_LINE = /^[ \t]*(?:`{3,}|~{3,})[ \t]*\r?$/;

export type ProposalBlock = { kind: string; body: string; unterminated?: boolean };

type Region = { start: number; end: number; block?: ProposalBlock };

type Parsed = {
  /** Real proposal fences: [start, end), the kind, where the body is, and whether a closing fence ended it. */
  fences: Array<{ start: number; end: number; kind: string; bodyStart: number; bodyEnd: number; closed: boolean; infoOnly: boolean }>;
  /** Ranges the parser shows as code, quote or HTML (examples), and ordinary fences. */
  protectedRanges: Array<[number, number]>;
  /** An ordinary fence still open at the end of the text, for the stream's line being written. */
  openOrdinaryFence: boolean;
  /** Fences that aren't proposals: where they start and whether a closing fence ended them (D7). */
  ordinaryFences: Array<{ start: number; end: number; closed: boolean }>;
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
  let start = 0;
  LINE_BREAK.lastIndex = 0;
  for (let match = LINE_BREAK.exec(text); match && match.index < at; match = LINE_BREAK.exec(text)) start = match.index + 1;
  return start;
}

function lineEnd(text: string, at: number): number {
  LINE_BREAK.lastIndex = at;
  const match = LINE_BREAK.exec(text);
  return match ? match.index : text.length;
}

/** Where the last line break ends a line in `text` (as CommonMark reads it), or -1. */
export function lastLineBreak(text: string): number {
  let last = -1;
  LINE_BREAK.lastIndex = 0;
  for (let match = LINE_BREAK.exec(text); match; match = LINE_BREAK.exec(text)) last = match.index;
  return last;
}

/** The parse of `text`: real proposal fences and protected ranges. */
function parseReply(text: string): Parsed {
  const source = text;
  // micromark drops a byte-order mark at the very start, so its offsets are one short after one.
  const shift = source.startsWith("\uFEFF") ? 1 : 0;
  const events = postprocess(parse().document().write(preprocess()(source, undefined, true)));
  for (const [kind, token] of events) {
    if (shift && kind === "enter") {
      token.start = { ...token.start, offset: token.start.offset + shift };
      token.end = { ...token.end, offset: token.end.offset + shift };
    }
  }
  const fences: Parsed["fences"] = [];
  const ordinaryFences: Parsed["ordinaryFences"] = [];
  const protectedRanges: Array<[number, number]> = [];
  let quoteDepth = 0;
  let listDepth = 0;
  let openOrdinaryFence = false;
  // A block open at the end reaches the text's very end (a container closed by a blank line doesn't).
  const textEnd = source.length;
  for (let index = 0; index < events.length; index += 1) {
    const [kind, token] = events[index]!;
    const start = token.start.offset;
    const end = token.end.offset;
    if (token.type === "blockQuote") {
      if (kind === "enter") {
        quoteDepth += 1;
        protectedRanges.push([start, end]);
      } else quoteDepth -= 1;
      continue;
    }
    if (token.type === "listOrdered" || token.type === "listUnordered") {
      listDepth += kind === "enter" ? 1 : -1;
      continue;
    }
    if (kind !== "enter") continue;
    if (token.type === "codeIndented" || token.type === "htmlFlow") {
      protectedRanges.push([start, end]);
      continue;
    }
    if (token.type !== "codeFenced") continue;
    // The fence's tokens up to its exit: the opening fence (info, meta), and a closing fence if any.
    let info = "";
    let openerEnd = start;
    let fenceTokens = 0;
    let depth = 0;
    let at = index + 1;
    for (; at < events.length; at += 1) {
      const [innerKind, inner] = events[at]!;
      if (inner.type === "codeFenced" && innerKind === "exit" && depth === 0) break;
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
      fences.push({ start, end, kind: kindName, bodyStart, bodyEnd: closeStart, closed, infoOnly: !info.trim() && !kindOnNextLine });
    } else {
      protectedRanges.push([start, end]);
      ordinaryFences.push({ start, end, closed });
      // Open at the end and at the top level: the line being written is its content or its closing fence.
      // (In a quote or a list, a line can end the container, and the fence with it.)
      if (!closed && end >= textEnd && quoteDepth === 0 && listDepth === 0) openOrdinaryFence = true;
      // A bare fence with nothing in it yet may still name its kind on the next line (D3).
      if (!closed && !info.trim() && contentStart >= textEnd) fences.push({ start, end, kind: "", bodyStart: end, bodyEnd: end, closed, infoOnly: true });
    }
  }
  return { fences, protectedRanges, openOrdinaryFence, ordinaryFences };
}

const inRanges = (ranges: Array<[number, number]>, at: number) => ranges.some(([from, to]) => at >= from && at < to);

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
 * the next line when it is only a fence. `undefined` when the JSON's line or the next line isn't in the
 * text yet (the stream holds it); the end and whether words follow on the line otherwise.
 */
function endAfterJson(text: string, jsonEnd: number, stream: boolean, parsed: Parsed): { end: number; words: boolean } | undefined {
  const le = lineEnd(text, jsonEnd);
  const rest = text.slice(jsonEnd, le);
  const runs = LEADING_FENCE_RUNS.exec(rest)![0].length;
  if (rest.slice(runs).replace(/\r$/, "").trim()) return { end: jsonEnd + runs, words: true };
  if (le >= text.length) return stream ? undefined : { end: le, words: false };
  const next = lineEnd(text, le + 1);
  if (stream && next >= text.length) return undefined;
  if (!FENCE_ONLY_LINE.test(text.slice(le + 1, next))) return { end: le, words: false };
  // D7: the fence-only line is the model's closing fence unless CommonMark reads it as the opener of a
  // code block that closes (one holding an example, say). Still open at the end of a stream: only later
  // lines decide.
  const opened = parsed.ordinaryFences.find((fence) => lineStart(text, fence.start) === le + 1);
  if (opened?.closed) return { end: le, words: false };
  if (opened && stream && opened.end >= text.length) return undefined;
  return { end: next, words: false };
}

/**
 * The reply split into its text and its proposal blocks (#416).
 *
 * `stream`: the text is the complete lines of a reply still being written. A block whose classification
 * later lines could still change (an unclosed real fence, a same-line JSON or opener whose end or next
 * line isn't here yet) is held: the result stops where it starts, and `held` is set. Every decision the
 * stream makes, the stored reply makes the same way on the same lines.
 */
export function splitProposalBlocks(replyText: string, options: { stream?: boolean } = {}): { text: string; blocks: ProposalBlock[]; held?: boolean; openOrdinaryFence?: boolean } {
  const stream = options.stream === true;
  let masked = replyText;
  const regions: Region[] = [];
  let cursor = 0;
  let heldAt = -1;
  let openOrdinaryFence = false;
  // Each pass handles the first candidate at or after `cursor`, takes its region out of the text the
  // parser reads (spaces, and a line break where text follows on the region's last line), and reads again.
  for (let guard = 0; guard < 10_000; guard += 1) {
    const parsed = parseReply(masked);
    openOrdinaryFence = parsed.openOrdinaryFence;
    const fence = parsed.fences.find((item) => item.start >= cursor);
    let textMatch: RegExpExecArray | undefined;
    TEXT_OPENER.lastIndex = cursor;
    for (let match = TEXT_OPENER.exec(masked); match; match = TEXT_OPENER.exec(masked)) {
      if (inRanges(parsed.protectedRanges, match.index) || parsed.fences.some((item) => match!.index >= item.start && match!.index < item.end)) continue;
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
      if (stream && open && fence.end >= masked.length) { heldAt = fence.start; break; }
      // D6: its JSON object ends before more text, and the block is unclosed, or closed by the fence of a
      // code block that opens after the JSON.
      const brace = masked[bodyStart] === "{" ? jsonObjectEnd(masked.slice(bodyStart, fence.bodyEnd)) : -1;
      const after = brace > 0 ? endAfterJson(masked, bodyStart + brace, stream, parsed) : undefined;
      const tail = after ? masked.slice(after.end, fence.bodyEnd) : "";
      const cut = Boolean(after && tail.trim() && (open || /(?:^|\n)[ \t]{0,3}(?:`{3,}|~{3,})/.test(tail)));
      if (cut) {
        region = { start: fence.start, end: after!.end, block: { kind: fence.kind, body: replyText.slice(bodyStart, bodyStart + brace) } };
      } else if (open && brace > 0 && !after && stream) {
        heldAt = fence.start;
        break;
      } else if (open && brace > 0 && after) {
        // Never closed, but its JSON ends with nothing after it (a closing fence on the JSON's line, say).
        region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: replyText.slice(bodyStart, bodyStart + brace) } };
      } else if (fence.closed) {
        region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: replyText.slice(bodyStart, fence.bodyEnd).replace(/\s+$/, "") } };
      } else {
        region = { start: fence.start, end: fence.end, block: { kind: fence.kind, body: replyText.slice(bodyStart, fence.end).replace(/\s+$/, ""), unterminated: true } };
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
          region = { start: openerStart, end: masked.length, block: { kind, body: replyText.slice(jsonStart).replace(/\s+$/, ""), unterminated: true } };
        } else {
          const after = endAfterJson(masked, jsonStart + end, stream, parsed);
          if (!after) { heldAt = openerStart; break; }
          const json = replyText.slice(jsonStart, jsonStart + end);
          // Words after the JSON: a block only with a persona proposal's shape (PM ruling); otherwise text.
          if (after.words && !(kind === "persona" && personaShaped(json))) {
            cursor = afterOpener;
            continue;
          }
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
            const bodyStart = le + 1 + (masked.slice(le + 1).search(/\S/) >>> 0);
            const end = masked[bodyStart] === "{" ? jsonObjectEnd(masked.slice(bodyStart)) : -1;
            if (masked[bodyStart] !== "{") {
              cursor = afterOpener;
              continue;
            }
            if (end < 0) {
              if (stream) { heldAt = openerStart; break; }
              region = { start: openerStart, end: masked.length, block: { kind, body: replyText.slice(bodyStart).replace(/\s+$/, ""), unterminated: true } };
            } else {
              const after = endAfterJson(masked, bodyStart + end, stream, parsed);
              if (!after) { heldAt = openerStart; break; }
              region = { start: openerStart, end: after.end, block: { kind, body: replyText.slice(bodyStart, bodyStart + end) } };
            }
          }
        }
      } else {
        cursor = afterOpener;
        continue;
      }
    }
    if (!region) break;
    regions.push(region);
    cursor = region.end;
    masked = maskRegion(masked, region);
  }
  return { ...render(replyText, regions, heldAt), blocks: regions.flatMap((region) => (region.block ? [region.block] : [])), ...(heldAt >= 0 ? { held: true } : {}), ...(openOrdinaryFence && heldAt < 0 ? { openOrdinaryFence: true } : {}) };
}

function personaShaped(json: string): boolean {
  try {
    return hasPersonaProposalShape(JSON.parse(json));
  } catch {
    return false;
  }
}

/** The text the parser reads with a region taken out: spaces, and a line break before text after it on its last line. */
function maskRegion(text: string, region: Region): string {
  const inner = text.slice(region.start, region.end).replace(/[^\n]/g, " ");
  const textAfter = text.slice(region.end, lineEnd(text, region.end)).trim().length > 0;
  const replaced = textAfter && inner.length > 0 && !inner.endsWith("\n") ? `${inner.slice(0, -1)}\n` : inner;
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
