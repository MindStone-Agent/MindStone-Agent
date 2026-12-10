// The PM's rule (b) for proposal blocks (#416), as a property a smoke can check on any reply.
//
// A departure from CommonMark is allowed where CommonMark alone would show real proposal JSON raw (a), or
// where our own removal of a block changes how the remaining text pairs (b). For (b): the text left after
// removal renders exactly as CommonMark renders the reply with each removed block cut out cleanly, never
// pulling neighbouring prose into a code box.
//
// The reference (PM ruling, round 6): the reply with each block cut out and replaced by a paragraph break. In
// a list an empty line would make a tight list loose, so there the line before ends with a hard line break.
//
// `ruleB(reply, stored, spans)` checks:
// - each span, on its own, is a proposal block and nothing else: its opener(s), fence-only lines and the kind
//   line (D3) taken off, what is left is exactly one JSON object (or nothing, a doubled opener), or a JSON
//   object cut off by the end of the reply. A span that also takes text fails, whatever the classifier thinks;
// - the stored text renders (micromark to HTML, the whole page) exactly as the reference does, built here
//   from the reply and the blocks' places with its own reading of lists;
// - a span that took a fence-only line after a block written in text (D7) is justified only where
//   CommonMark's pairing is wrong at that point: in the reply as it was then (the earlier blocks cut, this
//   one without that line), the code block that line opens is empty, never closed, or holds a fence of its
//   own kind it can't hold (prose pulled into a code box);
// - and the other way round: a fence-only line left right after a block written in text (one that didn't
//   close on its JSON line) doesn't open, in the clean cut, a code block that pairs wrongly (a missed D7).
// The approvals note, the fail-safe note and the 17th-block note are not part of the comparison.
import { micromark, parse, postprocess, preprocess } from "micromark";

// An opener that could start a block in text: a brace or nothing after the name. In a code block it counts as a
// fence of its own kind only with a JSON object that parses after it (wronglyPaired).
const KIND = /(?<![`~])(`{3,}|~{3,})[ \t]*(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-[a-z]+-proposal(?![A-Za-z0-9_-])[ \t]*(?:\{|\r?$)/i;
const NOTES = /\n*\((?:Waiting for your approval|I couldn't read a proposal|This reply was too long)[^\n]*\)\s*$/;

/** The contents of the code blocks micromark renders, line endings as `\n`. */
export function codeBlocks(md: string): string[] {
  return [...micromark(md).matchAll(/<pre><code[^>]*>([\s\S]*?)<\/code><\/pre>/g)].map((match) => match[1]!.replace(/\r\n?/g, "\n"));
}

const lineStartOf = (text: string, at: number) => Math.max(text.lastIndexOf("\n", at - 1), text.lastIndexOf("\r", at - 1)) + 1;

const lineEndOf = (text: string, at: number) => {
  const match = /\r\n|\r|\n/.exec(text.slice(at));
  return match ? at + match.index : text.length;
};


/**
 * What is wrong with a span as a proposal block, read on its own, or undefined: with a list's line break before
 * it, its openers (doubled ones too), fence-only lines and a kind line taken off, it must be one JSON object.
 */
export function spanProblem(original: string, span: [number, number], earlier: Array<[number, number]> = []): string | undefined {
  // Read in the text as it was when the block was cut: the earlier blocks taken out.
  let reply = original;
  let start = span[0];
  let end = span[1];
  for (const [from, to] of [...earlier].sort((a, b) => b[0] - a[0])) {
    if (to > span[0]) continue;
    // A span in a list starts with the line break before it (its hard break goes on the line before): that stays.
    const kept = /^(?:\r\n|\r|\n)/.exec(reply.slice(from, to))?.[0] ?? "";
    reply = reply.slice(0, from) + kept + reply.slice(to);
    start -= to - from - kept.length;
    end -= to - from - kept.length;
  }
  // A whole fenced block whose info names a kind is a block whatever it holds (a refused one too).
  let from = start;
  while (from < end && /[\r\n]/.test(reply[from]!)) from += 1;
  let to = end;
  while (to > from && /[\r\n]/.test(reply[to - 1]!)) to -= 1;
  for (const [kind, token] of postprocess(parse().document().write(preprocess()(reply, undefined, true)))) {
    if (kind !== "enter" || token.type !== "codeFenced" || lineStartOf(reply, token.start.offset) !== lineStartOf(reply, from)) continue;
    const blockEnd = token.end.offset;
    if (token.start.offset <= from && blockEnd === to && /^[ \t]*(?:`{3,}|~{3,})[^\r\n]*mindstone-[a-z]+-proposal/i.test(reply.slice(lineStartOf(reply, from)))) return undefined;
  }
  // A bare list marker before the opener goes with a block that is its item's whole text (#416 review P15).
  let body = reply.slice(start, end).replace(/^(?:\r\n|\r|\n)/, "").replace(/^[ \t]*(?:[-*+]|\d{1,9}[.)])[ \t]+(?=`{3,}|~{3,})/, "");
  const opener = /^[ \t]*(?:`{3,}|~{3,})[ \t]*(?:[A-Za-z0-9_+-]+[ \t]+)?(?:mindstone-[a-z]+-proposal)?/i;
  const lines = body.split(/\r\n|\r|\n/);
  const kept: string[] = [];
  for (let line of lines) {
    for (let match = opener.exec(line); match && match[0].length; match = opener.exec(line)) line = line.slice(match[0].length);
    if (/^[ \t]*mindstone-[a-z]+-proposal[ \t]*$/i.test(line)) continue;
    // A closing run after the JSON on its line (`{…}````).
    kept.push(line.replace(/[ \t]*(?:(?:`{3,}|~{3,})[ \t]*)+$/, ""));
  }
  body = kept.join("\n").trim();
  if (!body) return undefined;
  if (body[0] !== "{") return `it holds text that isn't the block: ${JSON.stringify(body.slice(0, 80))}`;
  let depth = 0;
  let inString = false;
  for (let index = 0; index < body.length; index += 1) {
    const char = body[index]!;
    if (inString) {
      if (char === "\\") index += 1;
      else if (char === '"') inString = false;
    } else if (char === '"') inString = true;
    else if (char === "{") depth += 1;
    else if (char === "}" && (depth -= 1) === 0) {
      return index === body.length - 1 ? undefined : `text after its JSON: ${JSON.stringify(body.slice(index + 1, index + 81))}`;
    }
  }
  return end >= reply.trimEnd().length ? undefined : "its JSON never closes, and the reply goes on";
}

/** The reference: the reply with each block cut out and replaced by a paragraph break (see above). */
export function referenceCut(reply: string, spans: Array<[number, number]>): string {
  let text = reply;
  let delta = 0;
  for (const [spanStart, spanEnd] of [...spans].sort((a, b) => a[0] - b[0])) {
    // The block itself: without a list's line break before it, or the line break that ends its lines.
    let start = spanStart + delta;
    const end0 = spanEnd + delta;
    while (start < end0 && /[\r\n]/.test(text[start]!)) start += 1;
    let end = end0;
    while (end > start && /[\r\n \t]/.test(text[end - 1]!)) end -= 1;
    const ls = lineStartOf(text, start);
    const kept = text.slice(ls, start).replace(/[ \t\uFEFF]+$/, "");
    const le = lineEndOf(text, end);
    const afterMatch = /\S/.exec(text.slice(end, le));
    const textAfter = afterMatch !== null;
    const afterAt = textAfter ? end + afterMatch!.index : le;
    // The line break ending the block's line (a line feed after the last line).
    const nl = /^(?:\r\n|\r|\n)/.exec(text.slice(le))?.[0] ?? "\n";
    // In a list, as CommonMark reads the reply then (micromark's list ranges, not a rule about lines: #416
    // review S2-2, so this checks the classifier's line rule instead of copying it). A bare list marker before
    // the block isn't text: the item is only the block, so the marker goes with it, and then whether the line
    // before is in a list decides; or it stays before the text after the block.
    const lists = listRanges(text);
    const inList = (at: number) => lists.some(([listFrom, listTo]) => at >= listFrom && at < listTo);
    // (The classifier's span takes the marker; one before the span is the same reading.)
    const bareMarker = /^[ \t]*(?:[-*+]|\d{1,9}[.)])$/.test(kept) || (!kept.trim() && /^[ \t]*(?:[-*+]|\d{1,9}[.)])[ \t]+(?=`{3,}|~{3,})/.test(text.slice(start, end0)));
    const previousLineStart = ls > 0 ? lineStartOf(text, ls - (text.startsWith("\r\n", ls - 2) ? 2 : 1)) : -1;
    const firstText = (lineAt: number) => lineAt + (/^[ \t]*/.exec(text.slice(lineAt))?.[0].length ?? 0);
    const blockInList = bareMarker ? previousLineStart >= 0 && inList(firstText(previousLineStart)) : inList(start);
    let from: number;
    let to: number;
    let put: string;
    if (bareMarker && textAfter) {
      from = ls + kept.length;
      to = afterAt;
      put = " ";
    } else if (kept.trim() && !bareMarker) {
      from = ls + kept.length;
      to = afterAt;
      put = blockInList ? (textAfter ? `  ${nl}` : "  ") : textAfter ? `${nl}${nl}` : nl;
    } else {
      const breakLength = le >= text.length ? 0 : text.startsWith("\r\n", le) ? 2 : 1;
      from = ls;
      to = textAfter ? afterAt : le + breakLength;
      put = "";
      if (ls > 0) {
        const previousStart = lineStartOf(text, ls - (text.startsWith("\r\n", ls - 2) ? 2 : 1));
        const previous = text.slice(previousStart, ls).replace(/(?:\r\n|\r|\n)$/, "");
        // The list goes on after the block: with the block replaced by an empty line (so a paragraph line after
        // it can't join the item's text as a lazy line), CommonMark still reads the next line in a list. Then a
        // hard break keeps the list tight, unless that line could underline a heading; else the break is a
        // paragraph's.
        const nextAt = to;
        const next = nextAt < text.length ? text.slice(nextAt, lineEndOf(text, nextAt)) : "";
        const broken = `${text.slice(0, ls)}${nl}${text.slice(nextAt)}`;
        const brokenLists = listRanges(broken);
        const nextFirst = ls + nl.length + (/^[ \t]*/.exec(next)?.[0].length ?? 0);
        const listGoesOn = textAfter || !next.trim() || (!/^[ \t]*(?:=+|-+)[ \t]*$/.test(next) && brokenLists.some(([listFrom, listTo]) => nextFirst >= listFrom && nextFirst < listTo));
        if (previous.trim() && blockInList && listGoesOn) {
          if (!/ {2}$/.test(previous)) {
            from = previousStart + previous.length;
            put = `  ${text.slice(from, ls)}`;
          }
        } else if (previous.trim()) put = nl;
      }
    }
    text = `${text.slice(0, from)}${put}${text.slice(to)}`;
    delta += put.length - (to - from);
  }
  return text;
}

/** The lists micromark reads in `md`, as [start, end) offsets (the reference's own reading of lists). */
export function listRanges(md: string): Array<[number, number]> {
  const ranges: Array<[number, number]> = [];
  for (const [kind, token] of postprocess(parse().document().write(preprocess()(md, undefined, true)))) {
    if (kind === "enter" && (token.type === "listOrdered" || token.type === "listUnordered")) ranges.push([token.start.offset, token.end.offset]);
  }
  return ranges;
}

/** The reply with each span cut out literally (no break): for where fences pair, which a break doesn't change. */
export function cleanCut(text: string, spans: Array<[number, number]>): string {
  let out = "";
  let at = 0;
  for (const [start, end] of [...spans].sort((a, b) => a[0] - b[0])) {
    if (start < at) continue;
    const lineStart = lineStartOf(text, start);
    let to = end;
    const lineBreak = /^[ \t]*(\r\n|\r|\n|$)/.exec(text.slice(end));
    if (lineBreak && !text.slice(lineStart, start).trim()) {
      // Its lines' whole text: from the line's start, and the line break that ends it.
      out += text.slice(at, lineStart);
      if (!/[\r\n]$/.test(text.slice(start, end))) to += lineBreak[0].length;
    } else out += text.slice(at, start);
    at = to;
  }
  return out + text.slice(at);
}

/** Whether the code block CommonMark opens on the line starting at `at` pairs wrongly; undefined when none starts there. */
export function wronglyPaired(md: string, at: number): boolean | undefined {
  const events = postprocess(parse().document().write(preprocess()(md, undefined, true)));
  for (let index = 0; index < events.length; index += 1) {
    const [kind, token] = events[index]!;
    if (kind !== "enter" || token.type !== "codeFenced" || lineStartOf(md, token.start.offset) !== at) continue;
    let fences = 0;
    let contentStart = -1;
    let contentEnd = -1;
    for (let next = index + 1; next < events.length; next += 1) {
      const [innerKind, inner] = events[next]!;
      if (inner.type === "codeFenced" && innerKind === "exit") break;
      if (inner.type === "codeFencedFence" && innerKind === "enter") {
        fences += 1;
        if (fences === 2) contentEnd = inner.start.offset;
      }
      if (inner.type === "codeFencedFence" && innerKind === "exit" && fences === 1) contentStart = inner.end.offset;
    }
    const content = md.slice(contentStart, fences === 2 ? contentEnd : token.end.offset);
    const run = /(`{3,}|~{3,})/.exec(md.slice(token.start.offset, contentStart))?.[1] ?? "";
    let ownKind = false;
    let lineAt = 0;
    for (const line of content.split(/\r\n|\r|\n/)) {
      const at = lineAt;
      lineAt += line.length + (content.startsWith("\r\n", at + line.length) ? 2 : 1);
      const fence = /^[ \t]{0,3}(`{3,}|~{3,})[ \t]*(\S.*)?$/.exec(line);
      if (fence?.[2] && fence[1]![0] === run[0] && fence[1]!.length >= run.length) { ownKind = true; break; }
      const opener = KIND.exec(line);
      if (!opener || opener[1]![0] !== run[0] || opener[1]!.length < run.length) continue;
      // Only a block written in text: a JSON object that parses after the name, on its line or from the next
      // (#416 review N1: a name in a code line isn't one).
      const after = opener[0].endsWith("{") ? line.slice(opener.index + opener[0].length - 1) : content.slice(at + line.length).trimStart();
      if (jsonAtStart(after)) { ownKind = true; break; }
    }
    return fences < 2 || !content.trim() || ownKind;
  }
  return undefined;
}

/** A span that took a fence-only line after a block written in text (D7): the span without that line. */
function withoutTakenFence(text: string, [spanStart, end]: [number, number]): [number, number] | undefined {
  // Not the line break a cut in a list starts with (the hard break goes on the line before).
  let start = spanStart;
  while (start < end && /[\r\n]/.test(text[start]!)) start += 1;
  // Nor a bare list marker the block took with it (#416 review P15).
  start += /^[ \t]*(?:[-*+]|\d{1,9}[.)])[ \t]+(?=`{3,}|~{3,})/.exec(text.slice(start, end))?.[0].length ?? 0;
  const firstLineStart = lineStartOf(text, start);
  // A real fence (its opener starts its line) closes with its own fence.
  if (/^[ \t]*(?:(?:[-*+]|\d{1,9}[.)])[ \t]+)?$/.test(text.slice(firstLineStart, start)) && /^[ \t]*(`{3,}|~{3,})/.test(text.slice(start))) return undefined;
  let last = end;
  while (last > start && /[\r\n]/.test(text[last - 1]!)) last -= 1;
  const lastLineStart = lineStartOf(text, last);
  if (lastLineStart <= start || !/^[ \t]*(`{3,}|~{3,})[ \t]*$/.test(text.slice(lastLineStart, last))) return undefined;
  let before = lastLineStart - 1;
  if (text[before] === "\n" && text[before - 1] === "\r") before -= 1;
  return [spanStart, before];
}

/** Whether `text` starts with a JSON object that parses. */
function jsonAtStart(text: string): boolean {
  if (!text.startsWith("{")) return false;
  let depth = 0;
  let inString = false;
  for (let index = 0; index < Math.min(text.length, 65_536); index += 1) {
    const char = text[index]!;
    if (inString) {
      if (char === "\\") index += 1;
      else if (char === '"') inString = false;
    } else if (char === '"') inString = true;
    else if (char === "{") depth += 1;
    else if (char === "}" && (depth -= 1) === 0) {
      try {
        JSON.parse(text.slice(0, index + 1));
        return true;
      } catch {
        return false;
      }
    }
  }
  return false;
}

export function ruleB(reply: string, stored: string, spans: Array<[number, number]>): { ok: true } | { ok: false; why: string } {
  for (const [index, span] of spans.entries()) {
    const problem = spanProblem(reply, span, spans.slice(0, index));
    if (problem) return { ok: false, why: `a span isn't only a proposal block: ${problem}` };
  }
  // Whitespace at the very end renders as nothing (the stored reply is trimmed there).
  // Line endings as `\n` (micromark writes the input's own).
  const got = micromark(stored.replace(NOTES, "").trimEnd()).replace(/\r\n?/g, "\n");
  const expected = micromark(referenceCut(reply, spans).trimEnd()).replace(/\r\n?/g, "\n");
  if (got !== expected) {
    let at = 0;
    while (got[at] === expected[at]) at += 1;
    return { ok: false, why: `it doesn't render as the reply with its blocks replaced by a paragraph break: ${JSON.stringify(got.slice(Math.max(0, at - 60), at + 80))} against ${JSON.stringify(expected.slice(Math.max(0, at - 60), at + 80))}` };
  }
  for (const [index, span] of spans.entries()) {
    const without = withoutTakenFence(reply, span);
    if (!without) continue;
    const then = [...spans.slice(0, index), without];
    const takenLine = lineStartOf(reply, span[1]);
    const at = cleanCut(reply.slice(0, takenLine), then.map(([start, end]) => [start, Math.min(end, takenLine)] as [number, number])).length;
    if (wronglyPaired(cleanCut(reply, then), at) === false) return { ok: false, why: "a D7 departure where CommonMark's pairing was right (the code block that line opens holds only code)" };
  }
  // The other direction: a fence-only line left right after a block written in text, whose JSON line it
  // didn't close, must not open a code block that pairs wrongly once the blocks are cut (a missed D7).
  const cut = cleanCut(reply, spans);
  for (const [spanStart, end] of spans) {
    if (withoutTakenFence(reply, [spanStart, end])) continue;
    let start = spanStart;
    while (start < end && /[\r\n]/.test(reply[start]!)) start += 1;
    const firstLineStart = lineStartOf(reply, start);
    if (!reply.slice(firstLineStart, start).trim() && /^[ \t]*(`{3,}|~{3,})/.test(reply.slice(start))) continue;
    if (/(`{3,}|~{3,})[ \t]*[\r\n]*$/.test(reply.slice(start, end))) continue;
    const lineBreak = /^[ \t]*(\r\n|\r|\n)/.exec(reply.slice(end));
    if (!lineBreak && !/[\r\n]$/.test(reply.slice(start, end))) continue;
    const nextStart = lineBreak ? end + lineBreak[0].length : end;
    const nextEnd = nextStart + (/^[^\r\n]*/.exec(reply.slice(nextStart))?.[0].length ?? 0);
    if (!/^[ \t]{0,3}(`{3,}|~{3,})[ \t]*$/.test(reply.slice(nextStart, nextEnd))) continue;
    if (spans.some(([from, to]) => nextStart >= from && nextStart < to)) continue;
    const at = cleanCut(reply.slice(0, nextStart), spans.map(([from, to]) => [from, Math.min(to, nextStart)] as [number, number]).filter(([from, to]) => from < to)).length;
    if (wronglyPaired(cut, at) === true) return { ok: false, why: "a fence-only line left right after a block's JSON opens a code block that pairs wrongly (prose pulled into a code box)" };
  }
  return { ok: true };
}

/** Replies made of the block forms, examples and prose that meet at block edges (seeded). */
export function* ruleBCorpus(seed: number, count: number): Generator<string> {
  let state = seed;
  const random = () => {
    state |= 0;
    state = (state + 0x6d2b79f5) | 0;
    let value = Math.imul(state ^ (state >>> 15), 1 | state);
    value = (value + Math.imul(value ^ (value >>> 7), 61 | value)) ^ value;
    return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
  };
  const pick = <T,>(items: T[]) => items[Math.floor(random() * items.length)]!;
  const B = "```";
  const name = () => pick(["mindstone-persona-proposal", "MindStone-Persona-Proposal", "json mindstone-persona-proposal"]);
  const persona = () => JSON.stringify({ id: pick(["wren", "kite", "owl"]), name: "W", voice: "Plain." });
  const memory = () => JSON.stringify({ path: `n${Math.floor(random() * 99)}.md`, content: "x" });
  const pieces = [
    () => `Here ${B}${name()} ${persona()}`, () => `Here ${B}${name()} ${persona()}${B} thanks`, () => `Here ${B}${name()}\n${persona()}\n${B}`,
    () => `Save: ${B}mindstone-memory-proposal\n${memory()}\n${B}`, () => { const fence = pick(["```", "````", "~~~"]); return `${fence}${name()}\n${persona()}\n${fence}`; },
    () => `${B}${name()}\n${persona()}`, () => `${B}${name()} ${persona()}\n${B}`, () => `${B}\nmindstone-persona-proposal\n${persona()}\n${B}`,
    () => `${B}bash\nnpm i\n${B}`, () => `${B}\nnpm run setup\n${B}`, () => `${B}markdown\n${B}${name()}\n${persona()}\n${B}\n${B}`,
    () => `${"`".repeat(4)}\n${B}${name()}\n${persona()}\n${B}\n${"`".repeat(4)}`, () => `> quote ${B}${name()} ${persona()}`, () => `> quote\nlazy ${B}${name()} ${persona()}`,
    () => `- item ${B}${name()} ${persona()}`, () => `- item\n  ${B}${name()}\n  ${persona()}\n  ${B}`, () => `    ${B}${name()} ${persona()}`,
    () => `<details>\n${B}${name()}\n${persona()}\n${B}\n</details>`, () => `Use ${B}${name()} {"id":"x"} like that.`, () => "Plain words here, a line of prose.",
    () => "- list item\n- another", () => "> quoted words", () => "Title\n===", () => "    indented code", () => "Now run:",
    () => `~~~text\nUse ~~~${name()} for the other form.\n~~~`, () => `~~~~${name()} ${persona()}\n~~~~`, () => `${B}js\nconst a = 1;\n${B}`,
    // The round-8 review's shapes (#416 review S2-2): text after a same-line block in a list item, top-level
    // blocks indented one to three spaces, setext underlines and rules after a block, a table, a block as a
    // list item's whole text, an item that goes on after a block, and a lazy line.
    () => `- Save: ${B}mindstone-memory-proposal ${memory()} done\n- next`, () => `- Save: ${B}${name()} ${persona()} done`,
    () => `${pick([" ", "  ", "   "])}${B}mindstone-memory-proposal\n${memory()}\n${B}`, () => `${pick([" ", "  "])}Here: ${B}${name()} ${persona()}`,
    () => pick(["---", "===", "  ---", "***"]), () => "| a | b |\n|---|---|", () => "| 1 | 2 |",
    () => `- ${B}mindstone-memory-proposal\n  ${memory()}\n  ${B}`, () => `1. ${B}${name()} ${persona()}`,
    () => `- Title\n  ${B}mindstone-memory-proposal\n  ${memory()}\n  ${B}\n  more of the item`, () => `- item\nlazy line ${B}${name()} ${persona()} after`,
  ];
  for (let index = 0; index < count; index += 1) {
    let reply = Array.from({ length: 1 + Math.floor(random() * 6) }, () => pick(pieces)()).map((piece, at) => (at ? pick(["\n", "\n\n"]) : "") + piece).join("");
    if (random() < 0.1) reply = reply.replace(/\n/g, "\r\n");
    yield reply;
  }
}
