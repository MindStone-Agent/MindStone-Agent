/**
 * The agent name rule both scopes use (#534, #391): the Admin's Agents page (`/admin/agents`) and a User's own agents
 * (`/user/agents`). One source for the rule, its text, and how names are compared.
 */

export const AGENT_NAME_MAX_CHARS = 60;
export const AGENT_NAME_RULE = `1 to ${AGENT_NAME_MAX_CHARS} characters of plain text on one line`;

/** What a name may not hold: line breaks and other control characters, format (zero-width, bidi) and invisible characters. */
const NAME_REFUSED = /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}͏ᅟᅠㅤﾠ⠀]|\p{M}{5,}/u;
/**
 * Characters that draw nothing (#543 review), by their Unicode property, not a list: every default-ignorable code point
 * (variation selectors, the Khmer inherent vowels, fillers...), so no name can look exactly like another's. The one
 * exception is a single U+FE0F (emoji presentation) straight after an emoji, so "Wren \u2764\uFE0F" still works; names
 * are compared without it (agentNameKey), so it can't make a second agent look like the first either.
 */
const NAME_INVISIBLE = /(?<!\p{Extended_Pictographic})\uFE0F|(?!\uFE0F)\p{Default_Ignorable_Code_Point}/u;
/**
 * A name of combining marks alone, spaces between them or not: they draw on nothing, so the name shows as nothing, or
 * dotted circles (#543 review).
 */
const NAME_ONLY_MARKS = /^[\p{M}\s]+$/u;

/**
 * The titles setup gives an agent before it has a name of its own: "MindStone Agent", "MindStone Agent Identity
 * Pending" and the installer's "Default MindStone Agent", in any case (the Console reads all three as no name yet, #543).
 * An agent named so would read as having no name yet, so no agent may be given one.
 */
export const SETUP_AGENT_TITLE = /^(?:default )?mindstone agent(?: identity pending)?$/i;

/** Why a name can't be used, in words a person can act on, or undefined when it can. */
export function agentNameProblem(value: unknown): string | undefined {
  if (typeof value !== "string") return `The name must be text: ${AGENT_NAME_RULE}.`;
  if (NAME_REFUSED.test(value)) return `The name has a line break or a character that isn't plain text: ${AGENT_NAME_RULE}.`;
  if (NAME_INVISIBLE.test(value)) return `The name has a character that isn't plain text: ${AGENT_NAME_RULE}.`;
  if (NAME_ONLY_MARKS.test(value.trim())) return `The name is only combining marks, which show nothing on their own: ${AGENT_NAME_RULE}.`;
  const length = [...value.trim()].length;
  if (length === 0) return `The name is empty: ${AGENT_NAME_RULE}.`;
  if (length > AGENT_NAME_MAX_CHARS) return `The name is ${length} characters: ${AGENT_NAME_RULE}.`;
  // Read in its compatibility form too, so "MindStone Agent" written with full-width letters is setup's title as well.
  if (SETUP_AGENT_TITLE.test(value.trim().normalize("NFKC"))) return "That name is the one setup gives an agent before it has a name of its own. Choose another name.";
  return undefined;
}

/**
 * Names compared as a person reads them: trimmed, compatibility forms folded, the emoji presentation selector (U+FE0F,
 * which the rule allows after an emoji and draws nothing of its own) left out, any case. So "Wren \u{1F600}" and
 * "Wren \u{1F600}\uFE0F" are one name (#543 review).
 */
export function agentNameKey(name: string): string {
  return name.trim().normalize("NFKC").replace(/\uFE0F/g, "").toLowerCase();
}

/** The model note a User's New agent form shows (`/user/agents/options`). */
export const USER_AGENT_MODEL_NOTE = "This choice is permanent for this agent.";

/** The model note the Admin's New agent form shows (`/admin/agents/options`). */
export const ADMIN_AGENT_MODEL_NOTE = "This agent's model was chosen when it was created and stays fixed, so its memory window and behavior stay consistent. As an Admin, you can change it with Change model.";
