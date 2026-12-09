// The PM's rule (b) for proposal blocks (#416), as a property a smoke can check on any reply.
//
// A departure from CommonMark is allowed where CommonMark alone would show real proposal JSON raw (a), or
// where our own removal of a block changes how the remaining text pairs (b). For (b): the text left after
// removal renders exactly as CommonMark renders the reply with each removed block cut out cleanly, never
// pulling neighbouring prose into a code box.
//
// `ruleB(reply, stored, spans)` checks, independently of the classifier:
// - the stored text's code blocks (rendered with micromark to HTML) are exactly those of the reply with each
//   removed span cut out cleanly (the block, its indent and the line break that ends it when it is its
//   lines' whole text; text before or after it on its line stays);
// - a span that took a fence-only line after a block written in text (D7) is justified only where
//   CommonMark's pairing is wrong at that point: in the reply as it was then (the earlier blocks cut, this
//   one without that line), the code block that line opens is empty, never closed, or holds a fence of its
//   own kind it can't hold (prose pulled into a code box);
// - and the other way round: a fence-only line left right after a block written in text (one that didn't
//   close on its JSON line) doesn't open, in the clean cut, a code block that pairs wrongly (a missed D7).
// The approvals note, the fail-safe note and the 17th-block note are not part of the comparison.
import { micromark, parse, postprocess, preprocess } from "micromark";

const KIND = /(`{3,}|~{3,})[ \t]*(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-[a-z]+-proposal/i;
const NOTES = /\n*\((?:Waiting for your approval|I couldn't read a proposal|This reply was too long)[^\n]*\)\s*$/;

/** The contents of the code blocks micromark renders, line endings as `\n`. */
export function codeBlocks(md: string): string[] {
  return [...micromark(md).matchAll(/<pre><code[^>]*>([\s\S]*?)<\/code><\/pre>/g)].map((match) => match[1]!.replace(/\r\n?/g, "\n"));
}

const lineStartOf = (text: string, at: number) => Math.max(text.lastIndexOf("\n", at - 1), text.lastIndexOf("\r", at - 1)) + 1;

/** The reply with each span cut out cleanly. */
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
    const ownKind = content.split(/\r\n|\r|\n/).some((line) => {
      const fence = /^[ \t]{0,3}(`{3,}|~{3,})[ \t]*(\S.*)?$/.exec(line);
      if (fence?.[2] && fence[1]![0] === run[0] && fence[1]!.length >= run.length) return true;
      const opener = KIND.exec(line);
      return Boolean(opener && opener[1]![0] === run[0] && opener[1]!.length >= run.length);
    });
    return fences < 2 || !content.trim() || ownKind;
  }
  return undefined;
}

/** A span that took a fence-only line after a block written in text (D7): the span without that line. */
function withoutTakenFence(text: string, [start, end]: [number, number]): [number, number] | undefined {
  const firstLineStart = lineStartOf(text, start);
  // A real fence (its opener starts its line) closes with its own fence.
  if (!text.slice(firstLineStart, start).trim() && /^[ \t]*(`{3,}|~{3,})/.test(text.slice(start))) return undefined;
  let last = end;
  while (last > start && /[\r\n]/.test(text[last - 1]!)) last -= 1;
  const lastLineStart = lineStartOf(text, last);
  if (lastLineStart <= start || !/^[ \t]*(`{3,}|~{3,})[ \t]*$/.test(text.slice(lastLineStart, last))) return undefined;
  let before = lastLineStart - 1;
  if (text[before] === "\n" && text[before - 1] === "\r") before -= 1;
  return [start, before];
}

export function ruleB(reply: string, stored: string, spans: Array<[number, number]>): { ok: true } | { ok: false; why: string } {
  const got = codeBlocks(stored.replace(NOTES, ""));
  const expected = codeBlocks(cleanCut(reply, spans));
  if (JSON.stringify(expected) !== JSON.stringify(got)) return { ok: false, why: `the code blocks differ from the clean cut's: ${JSON.stringify(got).slice(0, 160)} against ${JSON.stringify(expected).slice(0, 160)}` };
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
  for (const [start, end] of spans) {
    if (withoutTakenFence(reply, [start, end])) continue;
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
  ];
  for (let index = 0; index < count; index += 1) {
    let reply = Array.from({ length: 1 + Math.floor(random() * 6) }, () => pick(pieces)()).map((piece, at) => (at ? pick(["\n", "\n\n"]) : "") + piece).join("");
    if (random() < 0.1) reply = reply.replace(/\n/g, "\r\n");
    yield reply;
  }
}
