/** The longest part of a message that comes from a setting or a file (a name, a field, an address): longer is cut, so the fix always fits. */
const MAX_SHOWN = 120;

/** A name, field or address in a message: printable, and at most `max` characters (cut at the end, marked). */
export function shownInMessage(text: string, max = MAX_SHOWN): string {
  const printable = text.replace(/[\p{Cc}\p{Cf}\u2028\u2029]/gu, " ");
  return printable.length > max ? `${printable.slice(0, max)}...` : printable;
}
