/**
 * Word match for knowledge bases (#279): the words of a question, and the
 * share of them a text holds. Memory and transcript recall keep their own
 * rule (`memory/recall.ts`); this one is used for knowledge bases only, for
 * the question and the text alike.
 *
 * The rule:
 * - Text is lower-cased with `toLowerCase`, which does not depend on the
 *   host's locale, and split on anything that is not a letter, a mark, a
 *   number, `_` or `+`, in any script. A hyphen separates words.
 * - A word counts when it is 3 characters or longer, or holds a digit
 *   ("10", "7", "q3", "v2").
 * - A run of a script written without spaces between words (or, for Hangul,
 *   with short words) counts as its pairs of neighbouring characters, so a
 *   question matches text that shares two characters in a row with it.
 * - The words in KB_STOP_WORDS do not count, unless the question has no
 *   other word.
 * - A question counts at most KB_QUESTION_LIMITS.words words and
 *   KB_QUESTION_LIMITS.pairs pairs. Of a question with more, the first half
 *   of each limit and the last half are counted, and what is between them is
 *   not. A word longer than KB_QUESTION_LIMITS.wordChars characters is not
 *   counted.
 * - A counted word of four or more ASCII letters that is not found as asked
 *   is looked for in its simple plural or singular form (a trailing "s",
 *   "es" after s, x, z, ch or sh, "y" and "ies"), and found that way it
 *   counts as half a word.
 *
 * Apart from that plural rule, matching is literal: the same word, not
 * another form of it and not a synonym.
 */

/** Words too common to say what a question is about. They count only when a question has nothing else. */
export const KB_STOP_WORDS: ReadonlySet<string> = new Set([
  "the", "a", "an", "of", "to", "in", "is", "are", "and", "or", "for", "on", "at", "by", "be", "it", "this", "that", "with", "as",
  "do", "does", "what", "how", "about", "me", "my", "i", "you", "we", "who", "which", "when", "where", "why", "tell",
  "can", "was", "were", "has", "have", "had", "would", "should", "could", "any", "your", "our", "from", "there",
]);

const SEPARATORS = /[^\p{L}\p{M}\p{N}_+]+/u;
const HAS_DIGIT = /\p{N}/u;
const UNSPACED_CLASS = "\\p{scx=Han}\\p{scx=Hiragana}\\p{scx=Katakana}\\p{scx=Hangul}\\p{scx=Thai}\\p{scx=Lao}\\p{scx=Khmer}\\p{scx=Myanmar}";
/** A character of a script whose runs are matched by pairs of characters. */
const UNSPACED = new RegExp(`[${UNSPACED_CLASS}]`, "u");
const RUNS = new RegExp(`[${UNSPACED_CLASS}]+|[^${UNSPACED_CLASS}]+`, "gu");
const WORD_CHAR = /[\p{L}\p{M}\p{N}]/u;

/**
 * What a question counts, so the words a long pasted question is scored by
 * are no more than these: at most `words` distinct words and `pairs` distinct
 * pairs. A question with more keeps the first half of each limit (24 words,
 * 48 pairs) and the last half, so a question asked after a long pasted note,
 * or before one, is still counted; what is between them is not. A word longer
 * than `wordChars` characters is not counted either.
 */
export const KB_QUESTION_LIMITS = { words: 48, pairs: 96, wordChars: 64 };

/** Code units of one token that `RUNS` reads at a time: a longer run overflows the regular expression's stack. */
const RUN_SLICE = 65_536;

/**
 * The runs of one token, read in slices of `RUN_SLICE` code units (never
 * splitting a surrogate pair). A run that crosses a cut is split there: a
 * Latin word may count as its two pieces, and a run of Chinese, Japanese,
 * Korean or Thai writing loses one pair. Only a token over a slice long,
 * with no separator in it, reaches a cut.
 */
function* runsOf(token: string): Generator<string> {
  for (let at = 0; at < token.length; ) {
    let end = Math.min(at + RUN_SLICE, token.length);
    const last = token.charCodeAt(end - 1);
    if (end < token.length && last >= 0xd800 && last <= 0xdbff) end += 1;
    yield* token.slice(at, end).match(RUNS) ?? [];
    at = end;
  }
}

/**
 * The distinct items a question counts, of at most `limit`. Up to `limit`
 * distinct items: all of them, in the order each is first asked. More: the
 * first half of `limit`, then the last half of the others in the order each
 * is last asked. Holds at most `limit` and a half items, however long the
 * text.
 */
class Counted {
  readonly #half: number;
  readonly #head = new Set<string>();
  /** The items after the head in the order first asked, while there are no more than half a limit of them. */
  readonly #next = new Set<string>();
  /** The last items outside the head, in the order last asked. */
  readonly #tail = new Set<string>();
  #over = false;

  constructor(limit: number) {
    this.#half = limit / 2;
  }

  add(item: string): void {
    if (this.#head.has(item)) return;
    if (this.#head.size < this.#half) {
      this.#head.add(item);
      return;
    }
    if (!this.#over && !this.#next.has(item)) {
      if (this.#next.size < this.#half) this.#next.add(item);
      else this.#over = true;
    }
    this.#tail.delete(item);
    this.#tail.add(item);
    if (this.#tail.size > this.#half) this.#tail.delete(this.#tail.values().next().value!);
  }

  get size(): number {
    return this.#head.size + (this.#over ? this.#tail.size : this.#next.size);
  }

  list(): string[] {
    return [...this.#head, ...(this.#over ? this.#tail : this.#next)];
  }
}

/** What a word found in its plural or singular form counts, beside 1 for the word as asked. */
export const KB_OTHER_FORM_WEIGHT = 0.5;

/**
 * One thing a question is matched by: a whole word, or (`pair`) characters
 * found anywhere in the text. `common` marks a word of KB_STOP_WORDS, counted
 * because the question has nothing else. `stem` and `endings` are set for a
 * word that is also looked for in its plural or singular form: every form is
 * `stem` plus one of `endings`, and the first ending is the word as asked.
 */
export type KbQuestionWord = { text: string; pair: boolean; common?: boolean; stem?: string; endings?: string[] };

function keptWord(word: string): boolean {
  return (word.length >= 3 || HAS_DIGIT.test(word)) && word.length <= KB_QUESTION_LIMITS.wordChars;
}

const FOLDABLE = /^[a-z]{4,}$/;
const SIBILANT_END = /(?:s|x|z|ch|sh)$/;

/** The simple plural and singular forms of a word, without the word itself. */
function otherForms(word: string): string[] {
  const forms: string[] = [];
  // Plural.
  if (/[^aeiou]y$/.test(word)) forms.push(`${word.slice(0, -1)}ies`);
  else if (SIBILANT_END.test(word)) forms.push(`${word}es`);
  else forms.push(`${word}s`);
  // Singular.
  if (word.endsWith("ies")) forms.push(`${word.slice(0, -3)}y`);
  else if (word.endsWith("es") && SIBILANT_END.test(word.slice(0, -2))) forms.push(word.slice(0, -2), word.slice(0, -1));
  else if (word.endsWith("s") && !word.endsWith("ss")) forms.push(word.slice(0, -1));
  return forms.filter((form) => form.length >= 3);
}

function questionWord(text: string, common: boolean): KbQuestionWord {
  if (common || !FOLDABLE.test(text)) return common ? { text, pair: false, common } : { text, pair: false };
  const forms = [text, ...otherForms(text)];
  let shared = text.length;
  for (const form of forms) {
    let at = 0;
    while (at < shared && at < form.length && form[at] === text[at]) at += 1;
    shared = at;
  }
  return { text, pair: false, stem: text.slice(0, shared), endings: forms.map((form) => form.slice(shared)) };
}

/**
 * The words of a question that count for word match, each once: at most
 * KB_QUESTION_LIMITS.words words and KB_QUESTION_LIMITS.pairs pairs, and of a
 * question with more, the first half of each and the last half (see
 * `Counted`). The whole text is read, once: linear in the text.
 */
export function questionWords(text: string): KbQuestionWord[] {
  const words = new Counted(KB_QUESTION_LIMITS.words);
  const common = new Counted(KB_QUESTION_LIMITS.words);
  const pairs = new Counted(KB_QUESTION_LIMITS.pairs);
  const addWord = (word: string) => {
    if (keptWord(word)) (KB_STOP_WORDS.has(word) ? common : words).add(word);
  };
  const addPair = (pair: string) => pairs.add(pair);
  for (const token of text.toLowerCase().split(SEPARATORS)) {
    if (!token) continue;
    if (!UNSPACED.test(token)) {
      addWord(token);
      continue;
    }
    for (const run of runsOf(token)) {
      if (!UNSPACED.test(run)) {
        addWord(run);
        continue;
      }
      const characters = Array.from(run);
      if (characters.length === 1) addPair(run);
      for (let at = 0; at + 1 < characters.length; at += 1) addPair(characters[at]! + characters[at + 1]!);
    }
  }
  // "what is it": nothing else to go by, so the common words count.
  const counted = words.size === 0 && pairs.size === 0 ? common.list().map((word) => questionWord(word, true)) : words.list().map((word) => questionWord(word, false));
  return [...counted, ...pairs.list().map((pair) => ({ text: pair, pair: true }))];
}

/** Whether a question has something to say what it is about: a counted word that is not a common one, or a pair. */
export function questionHasOwnWords(words: KbQuestionWord[]): boolean {
  return words.some((word) => word.pair || !word.common);
}

/** Whether the character at `index` would make a word that ends or starts there longer. */
function continuesWord(text: string, index: number, before: boolean): boolean {
  const code = text.charCodeAt(index);
  if (code < 128) return (code >= 97 && code <= 122) || (code >= 48 && code <= 57) || code === 95 || code === 43 || (code >= 65 && code <= 90);
  let character = text[index]!;
  if (before && code >= 0xdc00 && code <= 0xdfff && index > 0) character = text.slice(index - 1, index + 1);
  else if (!before && code >= 0xd800 && code <= 0xdbff) character = text.slice(index, index + 2);
  // A character matched by pairs is a run of its own: a word beside it is still a whole word.
  return WORD_CHAR.test(character) && !UNSPACED.test(character);
}

/**
 * Bounds on the work one text costs a question. `wastedSteps`: characters
 * passed over at places that were no whole word before the text's own words
 * are gathered once and the rest of the question is looked up in them (text
 * made of long runs of one letter, against words that are shorter runs of
 * it). `pairsInOnePass`: from this many pairs, the text is read once for all
 * of them instead of once for each.
 */
export const KB_SCAN_LIMITS = { wastedSteps: 256, pairsInOnePass: 4 };

/** The words of a text, by the rule the question's words are made by. */
function textWords(lowered: string): Set<string> {
  const found = new Set<string>();
  for (const token of lowered.split(SEPARATORS)) {
    if (!token) continue;
    if (!UNSPACED.test(token)) {
      found.add(token);
      continue;
    }
    for (const run of token.match(RUNS) ?? []) if (!UNSPACED.test(run)) found.add(run);
  }
  return found;
}

type Scan = { wasted: number; words?: Set<string> };

/**
 * How well one word is found in `lowered`: 1 as asked, KB_OTHER_FORM_WEIGHT
 * in its plural or singular form only, 0 not at all. One pass over the text:
 * the forms share a start, so each place that start is found is checked for
 * every form. After a place that is no whole word, the search goes on past
 * the end of that run of word characters: nothing inside it can start a word.
 */
function wordFound(word: KbQuestionWord, lowered: string, scan: Scan): number {
  const stem = word.stem ?? word.text;
  if (scan.words === undefined && scan.wasted > KB_SCAN_LIMITS.wastedSteps) scan.words = textWords(lowered);
  if (scan.words) {
    if (scan.words.has(word.text)) return 1;
    return word.endings?.some((ending, form) => form > 0 && scan.words!.has(stem + ending)) ? KB_OTHER_FORM_WEIGHT : 0;
  }
  let found = 0;
  for (let at = lowered.indexOf(stem); at !== -1; ) {
    const stemEnd = at + stem.length;
    if (at === 0 || !continuesWord(lowered, at - 1, true)) {
      if (word.endings === undefined) {
        if (stemEnd === lowered.length || !continuesWord(lowered, stemEnd, false)) return 1;
      } else {
        for (let form = 0; form < word.endings.length; form += 1) {
          const ending = word.endings[form]!;
          const end = stemEnd + ending.length;
          if (!lowered.startsWith(ending, stemEnd) || (end !== lowered.length && continuesWord(lowered, end, false))) continue;
          if (form === 0) return 1;
          found = KB_OTHER_FORM_WEIGHT;
        }
      }
    }
    let next = stemEnd;
    while (next < lowered.length && continuesWord(lowered, next, false)) next += lowered.charCodeAt(next) >= 0xd800 && lowered.charCodeAt(next) <= 0xdbff ? 2 : 1;
    scan.wasted += 1 + next - stemEnd;
    at = lowered.indexOf(stem, next);
  }
  return found;
}

/** The pairs of a question by the code unit each starts with, made once for a question. */
type PairTable = { starts: Uint8Array; byStart: Map<number, number[]>; count: number };
const PAIR_TABLES = new WeakMap<KbQuestionWord[], PairTable | null>();

function pairTable(words: KbQuestionWord[]): PairTable | null {
  let table = PAIR_TABLES.get(words);
  if (table !== undefined) return table;
  const pairs = words.flatMap((word, index) => (word.pair ? [index] : []));
  table = null;
  if (pairs.length >= KB_SCAN_LIMITS.pairsInOnePass) {
    table = { starts: new Uint8Array(65536), byStart: new Map(), count: pairs.length };
    for (const index of pairs) {
      const code = words[index]!.text.charCodeAt(0);
      table.starts[code] = 1;
      const list = table.byStart.get(code);
      if (list) list.push(index);
      else table.byStart.set(code, [index]);
    }
  }
  PAIR_TABLES.set(words, table);
  return table;
}

/**
 * The share of the question's words found in `text`: a word as a whole word
 * (in its plural or singular form for half, see the rule above), a pair
 * anywhere. The text is scanned for each word, without building the set of
 * its own words (but see KB_SCAN_LIMITS): a knowledge base at its limit holds
 * thousands of parts, and each is scored on every turn that recalls.
 * `matched`, when given, is filled with the places in `words` of the words
 * found, in order.
 */
export function wordMatchScore(words: KbQuestionWord[], text: string, matched?: number[]): number {
  if (words.length === 0) return 0;
  const lowered = text.toLowerCase();
  const table = pairTable(words);
  let pairHits: Uint8Array | undefined;
  if (table) {
    // Every pair starts with a character outside ASCII: one pass over the text finds them all.
    pairHits = new Uint8Array(words.length);
    let left = table.count;
    for (let at = 0; at < lowered.length && left > 0; at += 1) {
      const code = lowered.charCodeAt(at);
      if (code < 128 || table.starts[code] === 0) continue;
      for (const index of table.byStart.get(code)!) {
        if (pairHits[index] === 0 && lowered.startsWith(words[index]!.text, at)) {
          pairHits[index] = 1;
          left -= 1;
        }
      }
    }
  }
  const scan: Scan = { wasted: 0 };
  let matches = 0;
  for (let index = 0; index < words.length; index += 1) {
    const word = words[index]!;
    let found: number;
    if (word.pair) found = pairHits ? pairHits[index]! : lowered.includes(word.text) ? 1 : 0;
    else found = wordFound(word, lowered, scan);
    if (found === 0) continue;
    matches += found;
    matched?.push(index);
  }
  return matches / words.length;
}
