/**
 * An uploaded document is indexed as parts (#279): consecutive passages that
 * together hold all of its text, so a fact anywhere in it can be recalled and
 * the passage that holds it is shown to the model whole.
 *
 * The limits, and why:
 * - `maxPartChars`: a part is shown in full in the prompt, and the turn's
 *   recall budget is 2,500 tokens by default (about 10,000 characters), so at
 *   least five parts of this size fit with their headers. The embedder is
 *   sent 6,000 characters of an entry at most (KB_EMBED_LIMITS), so a part is
 *   embedded whole.
 * - `maxParts`, per KB: every part's text is read from `index.json` and
 *   matched against the question on each turn that recalls, and each part is
 *   one entry for the embedder. Paragraphs are gathered into a part while
 *   they fit, so two parts next to each other hold more than `maxPartChars`
 *   together unless a heading parts them: one document of 5 MiB without
 *   headings (KB_DOCUMENT_LIMITS.maxTotalBytes) makes fewer than 7,000 parts.
 * - `maxHeadingChars`: a longer line is text, not a heading.
 *
 * Every step is linear in the length of the text: lines and split points are
 * found by walking character codes, with no pattern that can backtrack.
 */
export const KB_CHUNK_LIMITS = {
  maxPartChars: 1500,
  maxParts: 7000,
  maxHeadingChars: 200,
} as const;

export type KbDocumentPart = {
  /** The passage, as it is in the document (blank lines between its paragraphs are one blank line). */
  text: string;
  /** The nearest markdown heading at or above the start of the passage. */
  heading?: string;
};

const NEWLINE = 10;

function isSpace(code: number): boolean {
  return code === 32 || (code >= 9 && code <= 13);
}

/**
 * Where to cut `block` for a piece that starts at `from` and holds at most
 * `limit` characters: after the last sentence end or line break in the second
 * half of the piece, else after the last space there, else at the limit
 * (never between the two halves of a surrogate pair).
 */
function cutPoint(block: string, from: number, limit: number): number {
  const end = from + limit;
  const floor = from + Math.floor(limit / 2);
  for (let index = end - 1; index >= floor; index -= 1) {
    const code = block.charCodeAt(index);
    if (code === NEWLINE) return index + 1;
    // A full stop, question mark or exclamation mark followed by white space.
    if ((code === 46 || code === 63 || code === 33) && isSpace(block.charCodeAt(index + 1))) return index + 1;
  }
  for (let index = end - 1; index >= floor; index -= 1) {
    if (isSpace(block.charCodeAt(index))) return index + 1;
  }
  const last = block.charCodeAt(end - 1);
  return last >= 0xd800 && last <= 0xdbff ? end - 1 : end;
}

/** A markdown heading line's text and level (`# ` to `###### `), or undefined. `start` is the first character that is not white space. */
function headingLine(text: string, lineStart: number, start: number, end: number): { name: string; level: number } | undefined {
  if (start - lineStart > 3 || end - start > KB_CHUNK_LIMITS.maxHeadingChars || text.charCodeAt(start) !== 35) return undefined;
  let index = start;
  while (index < end && text.charCodeAt(index) === 35) index += 1;
  if (index - start > 6 || index === end) return undefined;
  const after = text.charCodeAt(index);
  if (after !== 32 && after !== 9) return undefined;
  const name = text.slice(index, end).trim();
  return name ? { name, level: index - start } : undefined;
}

/**
 * Split a document's text into parts of at most `maxChars` characters.
 * Paragraphs (text between blank lines) are kept whole and gathered into a
 * part while they fit. A paragraph longer than a part is cut after a sentence
 * or a line, else after a word, else at the limit. With `markdown`, a heading
 * line starts a new part and stays its first line, and each part records the
 * nearest heading above it; headings inside a fenced code block are text. A
 * `# ` heading that is the document's first heading is its title: it starts a
 * part like any heading, and is not recorded as the heading of a part.
 * Nothing but white space is dropped, and no part is blank.
 */
export function splitDocumentIntoParts(raw: string, options: { markdown: boolean; maxChars?: number }): KbDocumentPart[] {
  const maxChars = Math.max(16, options.maxChars ?? KB_CHUNK_LIMITS.maxPartChars);
  const text = raw.includes("\r") ? raw.replace(/\r\n?/g, "\n") : raw;
  const length = text.length;
  const parts: KbDocumentPart[] = [];
  let current = "";
  /** The heading in effect where the current part starts. */
  let currentHeading: string | undefined;
  /** The heading in effect now. */
  let heading: string | undefined;
  let onlyHeadings = true;

  const flush = () => {
    if (current) parts.push(currentHeading ? { text: current, heading: currentHeading } : { text: current });
    current = "";
    onlyHeadings = true;
  };
  const append = (block: string) => {
    if (!current) currentHeading = heading;
    current = current ? `${current}\n\n${block}` : block;
  };
  const addHeading = (block: string, name: string | undefined) => {
    // Headings with nothing between them stay together, while they fit.
    if (current && (!onlyHeadings || current.length + 2 + block.length > maxChars)) flush();
    heading = name;
    append(block);
    currentHeading = name;
  };
  const addParagraph = (block: string) => {
    if (current && current.length + 2 + block.length > maxChars) {
      // A heading stays with the start of a long paragraph under it when half a part is left.
      const room = maxChars - current.length - 2;
      if (onlyHeadings && room >= maxChars / 2 && block.length > maxChars) {
        const cut = cutPoint(block, 0, room);
        append(block.slice(0, cut).trimEnd());
        let next = cut;
        while (next < block.length && isSpace(block.charCodeAt(next))) next += 1;
        block = block.slice(next);
      }
      flush();
    }
    let from = 0;
    while (block.length - from > maxChars) {
      const cut = cutPoint(block, from, maxChars);
      const piece = block.slice(from, cut).trimEnd();
      if (piece) {
        append(piece);
        flush();
      }
      from = cut;
      while (from < block.length && isSpace(block.charCodeAt(from))) from += 1;
    }
    const rest = from === 0 ? block : block.slice(from);
    if (rest) {
      append(rest);
      onlyHeadings = false;
    }
  };

  let lineStart = 0;
  let paragraphStart = -1;
  let paragraphEnd = -1;
  let inFence = false;
  let sawHeading = false;
  const endParagraph = () => {
    if (paragraphStart !== -1) addParagraph(text.slice(paragraphStart, paragraphEnd));
    paragraphStart = -1;
  };
  while (lineStart < length) {
    let firstInk = -1;
    let lastInk = -1;
    let lineEnd = lineStart;
    for (; lineEnd < length; lineEnd += 1) {
      const code = text.charCodeAt(lineEnd);
      if (code === NEWLINE) break;
      if (!isSpace(code)) {
        if (firstInk === -1) firstInk = lineEnd;
        lastInk = lineEnd;
      }
    }
    if (firstInk === -1) {
      endParagraph();
    } else {
      let found: { name: string; level: number } | undefined;
      if (options.markdown) {
        const mark = text.charCodeAt(firstInk);
        // A fence opens or closes on a line that starts with ``` or ~~~.
        if ((mark === 96 || mark === 126) && text.charCodeAt(firstInk + 1) === mark && text.charCodeAt(firstInk + 2) === mark && firstInk - lineStart <= 3) {
          inFence = !inFence;
        } else if (!inFence) {
          found = headingLine(text, lineStart, firstInk, lastInk + 1);
        }
      }
      if (found) {
        endParagraph();
        addHeading(text.slice(firstInk, lastInk + 1), found.level === 1 && !sawHeading ? undefined : found.name);
        sawHeading = true;
      } else {
        if (paragraphStart === -1) paragraphStart = lineStart;
        paragraphEnd = lastInk + 1;
      }
    }
    lineStart = lineEnd + 1;
  }
  endParagraph();
  flush();
  return parts;
}
