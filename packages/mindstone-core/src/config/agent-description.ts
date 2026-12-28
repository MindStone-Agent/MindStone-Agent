/** The longest agent description, in characters (code points) after trimming. */
export const AGENT_DESCRIPTION_MAX_CHARS = 160;

/**
 * What an agent description may not hold: control characters (tab, newline
 * and CR among them), format characters (zero-width, bidirectional and tag
 * characters, the soft hyphen), unpaired surrogates, the line and paragraph
 * separators, a few letters that render as nothing, and a run of five or more
 * combining marks. Format characters include the zero-width joiner, so an
 * emoji built from several joined ones is refused too. A starter identity on the
 * Agents page is held to the same class, less line breaks and tabs (#674).
 */
export const AGENT_DESCRIPTION_REFUSED = /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}\u034F\u115F\u1160\u3164\uFFA0\u2800]|\p{M}{5,}/u;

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
  return agentDescriptionProblem(value) === undefined
    ? { valid: true, ...(typeof value === "string" && value.trim() ? { description: value.trim() } : {}) }
    : { valid: false };
}

/** The rule, as a client shows it next to the field. */
export const AGENT_DESCRIPTION_RULE = `one line of plain text, at most ${AGENT_DESCRIPTION_MAX_CHARS} characters`;

const LINE_BREAK = /[\n\r\u0085\u2028\u2029]/;

/**
 * Why an `agents.<id>.description` value can't be stored, in words an admin can act on, or undefined when
 * it can (readAgentDescription's `valid`). The admin API refuses a description it gives a reason for (#452),
 * and `mindstone doctor` warns about one in config.json.
 */
export function agentDescriptionProblem(value: unknown): string | undefined {
  if (typeof value !== "string") return `must be text: ${AGENT_DESCRIPTION_RULE}`;
  if (LINE_BREAK.test(value)) return `has a line break: ${AGENT_DESCRIPTION_RULE}`;
  if (AGENT_DESCRIPTION_REFUSED.test(value)) return `has a character that isn't plain text (a control, format or invisible character): ${AGENT_DESCRIPTION_RULE}`;
  const length = [...value.trim()].length;
  if (length > AGENT_DESCRIPTION_MAX_CHARS) return `is ${length} characters: ${AGENT_DESCRIPTION_RULE}`;
  return undefined;
}
