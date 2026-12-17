/**
 * A model's context window as pages of text (#534), the one rule every agents `options` response uses, so the Admin's
 * and a User's forms show the same number for the same model. A page is about 650 tokens: roughly 500 words of
 * ordinary prose. The count is approximate and rounded down to a whole page.
 */
export const TOKENS_PER_PAGE = 650;

/** About how many pages a context window of `tokens` holds; undefined when the size isn't known (not a positive number). */
export function pagesForTokens(tokens: unknown): number | undefined {
  if (typeof tokens !== "number" || !Number.isFinite(tokens) || tokens <= 0) return undefined;
  return Math.floor(tokens / TOKENS_PER_PAGE);
}
