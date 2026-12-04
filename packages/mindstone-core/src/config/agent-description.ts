/** The longest agent description, in characters (code points) after trimming. */
export const AGENT_DESCRIPTION_MAX_CHARS = 160;

/**
 * What an agent description may not hold: control characters (tab, newline
 * and CR among them), format characters (zero-width, bidirectional and tag
 * characters, the soft hyphen), unpaired surrogates, the line and paragraph
 * separators, a few letters that render as nothing, and a run of five or more
 * combining marks. Format characters include the zero-width joiner, so an
 * emoji built from several joined ones is refused too.
 */
const AGENT_DESCRIPTION_REFUSED = /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}\u034F\u115F\u1160\u3164\uFFA0\u2800]|\p{M}{5,}/u;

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
