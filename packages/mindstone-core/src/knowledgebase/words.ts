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
 *
 * Matching is literal: the same word, not another form of it and not a synonym.
 */

/** Words too common to say what a question is about. They count only when a question has nothing else. */
export const KB_STOP_WORDS: ReadonlySet<string> = new Set([
  "the", "a", "an", "of", "to", "in", "is", "are", "and", "or", "for", "on", "at", "by", "be", "it", "this", "that", "with", "as",
  "do", "does", "what", "how", "about", "me", "my", "i", "you", "we", "who", "which", "when", "where", "why", "tell",
]);

const SEPARATORS = /[^\p{L}\p{M}\p{N}_+]+/u;
const HAS_DIGIT = /\p{N}/u;
const UNSPACED_CLASS = "\\p{scx=Han}\\p{scx=Hiragana}\\p{scx=Katakana}\\p{scx=Hangul}\\p{scx=Thai}\\p{scx=Lao}\\p{scx=Khmer}\\p{scx=Myanmar}";
/** A character of a script whose runs are matched by pairs of characters. */
const UNSPACED = new RegExp(`[${UNSPACED_CLASS}]`, "u");
const RUNS = new RegExp(`[${UNSPACED_CLASS}]+|[^${UNSPACED_CLASS}]+`, "gu");
const WORD_CHAR = /[\p{L}\p{M}\p{N}]/u;

/** One thing a question is matched by: a whole word, or (`pair`) characters found anywhere in the text. */
export type KbQuestionWord = { text: string; pair: boolean };

function keptWord(word: string): boolean {
  return word.length >= 3 || HAS_DIGIT.test(word);
}

/** The words of a question that count for word match, each once. Linear in the text. */
export function questionWords(text: string): KbQuestionWord[] {
  const words = new Set<string>();
  const pairs = new Set<string>();
  for (const token of text.toLowerCase().split(SEPARATORS)) {
    if (!token) continue;
    if (!UNSPACED.test(token)) {
      if (keptWord(token)) words.add(token);
      continue;
    }
    for (const run of token.match(RUNS) ?? []) {
      if (!UNSPACED.test(run)) {
        if (keptWord(run)) words.add(run);
        continue;
      }
      const characters = Array.from(run);
      if (characters.length === 1) pairs.add(run);
      for (let at = 0; at + 1 < characters.length; at += 1) pairs.add(characters[at]! + characters[at + 1]!);
    }
  }
  let counted = [...words].filter((word) => !KB_STOP_WORDS.has(word));
  // "what is it": nothing else to go by, so the common words count.
  if (counted.length === 0 && pairs.size === 0) counted = [...words];
  return [...counted.map((word) => ({ text: word, pair: false })), ...[...pairs].map((pair) => ({ text: pair, pair: true }))];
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
 * The share of the question's words found in `text`: a word as a whole word,
 * a pair anywhere. The text is scanned for each word, without building the
 * set of its own words: a knowledge base at its limit holds thousands of
 * parts, and each is scored on every turn that recalls.
 */
export function wordMatchScore(words: KbQuestionWord[], text: string): number {
  if (words.length === 0) return 0;
  const lowered = text.toLowerCase();
  let matches = 0;
  for (const word of words) {
    if (word.pair) {
      if (lowered.includes(word.text)) matches += 1;
      continue;
    }
    for (let at = lowered.indexOf(word.text); at !== -1; at = lowered.indexOf(word.text, at + 1)) {
      const end = at + word.text.length;
      if ((at === 0 || !continuesWord(lowered, at - 1, true)) && (end === lowered.length || !continuesWord(lowered, end, false))) {
        matches += 1;
        break;
      }
    }
  }
  return matches / words.length;
}
