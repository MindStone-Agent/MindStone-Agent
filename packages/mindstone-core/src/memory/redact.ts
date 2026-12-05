/**
 * Credentials that are easy to recognise, masked before chat text goes into
 * the recall index (#106 review): a key the owner pastes into one chat is not
 * recalled into the next. Textual heuristics, not a guarantee; a secret with
 * no recognisable shape (a passphrase) is not caught here.
 *
 * Every pattern must stay linear in the length of the text: this runs on the
 * gateway's event loop over text an agent may have written. A pattern can
 * start only where the character before it could not be part of the same
 * run, and takes the whole run at once, so a long run is scanned once.
 */
const SECRET_PATTERNS: RegExp[] = [
  // PEM and PGP private key blocks; a block with no END line is masked to the end of the text.
  /-----BEGIN [A-Z ]{0,40}PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z ]{0,40}PRIVATE KEY(?: BLOCK)?-----|$)/g,
  // sk- keys, with "-" and "_" anywhere in the body.
  /\bsk-[A-Za-z0-9_-]{16,}/g,
  // Stripe live keys.
  /\b[sr]k_live_[A-Za-z0-9]{16,}/g,
  /\bxox[abprs]-[A-Za-z0-9-]{10,}/g,
  /\bgh[pousr]_[A-Za-z0-9]{20,}/g,
  /\bgithub_pat_[A-Za-z0-9_]{20,}/g,
  /\bglpat-[A-Za-z0-9_-]{20,}/g,
  /\bnpm_[A-Za-z0-9]{36,}/g,
  // AWS access key ids, long-lived and temporary. The secret key has no shape of its own.
  /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/g,
  /\bAIza[0-9A-Za-z_-]{35}\b/g,
  // Three-part JWTs, from the start of a run of token characters.
  /(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g,
];

export const REDACTED_SECRET = "[redacted secret]";

export function redactSecrets(text: string): string {
  return SECRET_PATTERNS.reduce((result, pattern) => result.replace(pattern, REDACTED_SECRET), text);
}
