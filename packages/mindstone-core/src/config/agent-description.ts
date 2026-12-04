/** The longest agent description, in characters (code points) after trimming. */
export const AGENT_DESCRIPTION_MAX_CHARS = 160;

/**
 * Characters an agent description may not hold: C0 and C1 controls (tab,
 * newline and CR among them), the line and paragraph separators, and the
 * zero-width and bidirectional formatting characters.
 */
const AGENT_DESCRIPTION_REFUSED = /[\u0000-\u001F\u007F-\u009F\u200B-\u200F\u2028-\u202E\u2060-\u2069\uFEFF]/;

/**
 * Reads an `agents.<id>.description` value: one line of display text that a
 * client can show under the agent's name. `valid` says whether the value may be
 * stored: a string with none of the refused characters that is, once trimmed,
 * empty or at most AGENT_DESCRIPTION_MAX_CHARS characters. `description` is the
 * trimmed text to publish, present only for a valid value that isn't empty; an
 * empty or blank string is valid and means "no description".
 *
 * The one check for both sides: the admin API's safe setting uses `valid`, and
 * system status publishes `description`, so a value written by hand that
 * doesn't pass is left out of status.
 */
export function readAgentDescription(value: unknown): { valid: boolean; description?: string } {
  if (typeof value !== "string" || AGENT_DESCRIPTION_REFUSED.test(value)) return { valid: false };
  const trimmed = value.trim();
  if (!trimmed) return { valid: true };
  if ([...trimmed].length > AGENT_DESCRIPTION_MAX_CHARS) return { valid: false };
  return { valid: true, description: trimmed };
}
