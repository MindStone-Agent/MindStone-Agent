/**
 * Credentials that are easy to recognise, masked before chat text goes into
 * the recall index (#106 review): a key the owner pastes into one chat is not
 * recalled into the next. Textual heuristics, not a guarantee; a secret with
 * no recognisable shape (a passphrase) is not caught here.
 *
 * Every pattern must stay linear in the length of the text: this runs on the
 * gateway's event loop over text an agent may have written. No pattern may
 * have a part that can fail after an unbounded scan from a start that the
 * same run offers again a few characters on: either the pattern takes a
 * whole run with nothing after it to fail on, or it can start only where the
 * character before it is not part of the run. scripts/smoke-redact.sh times
 * each one on text built from its own prefix.
 */
const SECRET_PATTERNS: RegExp[] = [
  // PEM and PGP private key blocks; a block with no END line is masked to the end of the text.
  /-----BEGIN [A-Z ]{0,40}PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z ]{0,40}PRIVATE KEY(?: BLOCK)?-----|$)/g,
  // sk- keys, with "-" and "_" anywhere in the body. To leave hyphenated words
  // that start with "sk-" alone (a file or branch name), the key must either
  // carry a known vendor segment or hold 16 characters in a row without a
  // hyphen. It starts only at the beginning of a run of key characters.
  /(?<![A-Za-z0-9_-])sk-(?:(?:ant|proj|or|svcacct|admin)-|(?=[A-Za-z0-9_-]*?[A-Za-z0-9_]{16}))[A-Za-z0-9_-]{16,}/g,
  // Stripe live keys.
  /\b[sr]k_live_[A-Za-z0-9]{16,}/g,
  /\bxox[abprs]-[A-Za-z0-9-]{10,}/g,
  /\bgh[pousr]_[A-Za-z0-9]{20,}/g,
  /\bgithub_pat_[A-Za-z0-9_]{20,}/g,
  // GitLab tokens, with the dotted suffix of the newer format.
  /\bglpat-[A-Za-z0-9_-]{20,}(?:\.[A-Za-z0-9]{2,9}){0,2}/g,
  // npm tokens: exactly 36 characters after the prefix.
  /\bnpm_[A-Za-z0-9]{36}(?![A-Za-z0-9])/g,
  // AWS access key ids. The secret key has no shape of its own. A temporary id
  // (ASIA) must hold a digit, so an upper-case word that starts with ASIA stays.
  /\bAKIA[0-9A-Z]{16}(?![0-9A-Za-z])/g,
  /\bASIA(?=[A-Z]{0,15}[0-9])[0-9A-Z]{16}(?![0-9A-Za-z])/g,
  // Google API keys. The body may end in "-" or "_", so the end is checked by what follows.
  /\bAIza[0-9A-Za-z_-]{35}(?![0-9A-Za-z_-])/g,
  // Three-part JWTs, from the start of a run of token characters.
  /(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g,
];

export const REDACTED_SECRET = "[redacted secret]";

export function redactSecrets(text: string): string {
  return SECRET_PATTERNS.reduce((result, pattern) => result.replace(pattern, REDACTED_SECRET), text);
}

/**
 * Where the same credential shapes occur in `text`, as half-open [start, end) spans of the original
 * text, sorted by start and possibly overlapping (classification's `credential` detector, #324).
 * `matchAll` copies each pattern, so the shared `lastIndex` is never touched.
 */
export function findSecretSpans(text: string): Array<{ start: number; end: number }> {
  const spans: Array<{ start: number; end: number }> = [];
  for (const pattern of SECRET_PATTERNS) {
    for (const match of text.matchAll(pattern)) {
      if (match[0].length === 0) continue;
      spans.push({ start: match.index, end: match.index + match[0].length });
    }
  }
  return spans.sort((a, b) => a.start - b.start || b.end - a.end);
}
