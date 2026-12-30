/**
 * Does one text already hold another (#199 part 1)? A plain token comparison, no model: both texts are normalized
 * the same way and compared as sets of content words. The use check asks it of the owner's typed words (does the owner
 * already say what the memory says?), and any caller may ask it with its own threshold, set on its own calibration set.
 *
 * Normalization: NFKC, lowercase, curly apostrophes made straight, a negative contraction folded to "not" ("doesn't",
 * "don't", "can't" and "won't" each give "not"), split on every run of characters that are not letters or digits,
 * single letters dropped (so "owner's" gives "owner"), and a fixed list of English function words dropped. Negations
 * are kept as words, and with `within` a negation in `text` is always among the words considered: a memory that adds a
 * "not" to words the owner used is not held by the owner's text, even when the reply words it another way. No
 * stemming: "meeting" and "meetings" are different words.
 */

/** Negation words: kept, and always considered with `within`. */
export const HOLD_NEGATIONS: ReadonlySet<string> = new Set(["no", "not", "never", "nothing", "none", "nobody", "nowhere", "neither", "nor", "without"]);

/** English function words left out of the comparison. Negations are deliberately absent from this list. */
const FUNCTION_WORDS = new Set([
  "a", "an", "the", "and", "or", "but", "if", "then", "so", "than", "as", "of", "to", "in", "on", "at", "by", "for",
  "from", "with", "into", "onto", "about", "over", "under", "up", "down", "out", "off", "is", "are", "was", "were",
  "be", "been", "being", "am", "has", "have", "had", "do", "does", "did", "will", "would", "shall", "should", "can",
  "could", "may", "might", "must", "it", "its", "this", "that", "these", "those", "there", "here", "i", "me", "my",
  "mine", "we", "us", "our", "ours", "you", "your", "yours", "he", "him", "his", "she", "her", "hers", "they", "them",
  "their", "theirs", "what", "which", "who", "whom", "whose", "when", "where", "why", "how", "all", "any", "each",
  "some", "such", "just", "also", "too", "very", "please", "ok", "okay", "hi", "hello", "thanks", "thank",
  "owner", "user", "assistant", "ll", "ve", "re",
]);

/** The words a text is compared by (normalized, function words out, negations kept). */
export function holdTokens(text: string): Set<string> {
  const normalized = text.normalize("NFKC").toLowerCase().replace(/[‘’ʼ]/g, "'")
    .replace(/\bcan't\b/g, "can not").replace(/\bwon't\b/g, "will not").replace(/n't\b/g, " not");
  const out = new Set<string>();
  for (const token of normalized.split(/[^\p{L}\p{N}]+/u)) {
    if (!token) continue;
    if (token.length === 1 && !/\p{N}/u.test(token)) continue;
    if (FUNCTION_WORDS.has(token)) continue;
    out.add(token);
  }
  return out;
}

export type TextHolds = {
  /** Whether `holder` holds `text`: at least one word considered, and the share held at or above the threshold. */
  held: boolean;
  /** The share of the considered words that `holder` has (0 when none are considered). */
  share: number;
  /** How many words were considered. */
  considered: number;
};

/**
 * Whether `holder` already holds `text`. The words considered are `text`'s, or, with `within`, those of `text` that
 * `within` also has (the use check: the words a reply shares with a memory) plus `text`'s negations. Held when at least
 * one word is considered and the share `holder` has is at least `threshold` (0 to 1).
 */
export function textHolds(input: { holder: string; text: string; within?: string; threshold: number }): TextHolds {
  const holder = holdTokens(input.holder);
  let considered = holdTokens(input.text);
  if (input.within !== undefined) {
    const within = holdTokens(input.within);
    considered = new Set([...considered].filter((token) => within.has(token) || HOLD_NEGATIONS.has(token)));
  }
  if (considered.size === 0) return { held: false, share: 0, considered: 0 };
  let n = 0;
  for (const token of considered) if (holder.has(token)) n += 1;
  const share = n / considered.size;
  return { held: share >= input.threshold, share, considered: considered.size };
}
